const std = @import("std");
const test_tier = @import("test_tier");
const skill_runtime = @import("../../skills/skill_runtime.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const builtin = @import("builtin");
const agent_steps = @import("../../config/agent_steps.zig");
const git_style = @import("../../config/git_style.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const model_provider = @import("../../config/model_provider.zig");
const types = @import("../../shared/types.zig");
const worker_runtime = @import("../worker_runtime.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const session_runtime = @import("../../session/session.zig");
const session_codec = @import("../../session/session_codec.zig");
const otel = @import("../../telemetry/telemetry.zig");
const gateway_error_format = @import("../../shared/gateway_error_format.zig");
const mem_utils = @import("../../shared/mem_utils.zig");
const text_utils = @import("../../shared/text_utils.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const io_mod = @import("../../shared/io.zig");
const host_target = @import("../../hosts/target.zig");
const credential_authority = @import("../../auth/credential_authority.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const tool_projection = @import("../../tooling/tool_projection.zig");
const command_result_mapping = @import("../../tooling/command_result_mapping.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tooling_tool_admission = @import("../../tooling/tool_admission.zig");
const tool_args = @import("../../tooling/tool_args.zig");
const hooks = @import("../../hooks/hooks.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const tool_preparation = @import("../tool_preparation.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const auto_classifier_context = @import("../../permissions/auto_classifier_context.zig");

const runtime_config = @import("config.zig");
const runtime_finalization = @import("finalization.zig");
const runtime_deps = @import("deps.zig");
const runtime_lifecycle = @import("lifecycle.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const runtime_context_compaction = @import("context_compaction.zig");
const compaction_activity = @import("../../output/compaction_activity.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_gateway_step = @import("gateway_step.zig");
const runtime_look_contracts = @import("look_contracts.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const runtime_assistant_stream = @import("assistant_stream.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
const runtime_execution_memory = @import("execution_memory.zig");
const runtime_agent = @import("agent.zig");
const runtime_context_deltas = @import("context_deltas.zig");
const runtime_tool_admission = @import("tool_admission.zig");
const runtime_interruption = @import("interruption.zig");
const runtime_parallel_execution = @import("parallel_execution.zig");
const runtime_tool_batch = @import("tool_batch.zig");
const model_response_recovery = @import("model_response_recovery.zig");
const i18n = @import("../../i18n/i18n.zig");
const localized_text = @import("../../i18n/localized_text.zig");
const tool_mcp_runtime = @import("../../tooling/tool_mcp_runtime.zig");
const snapcompact_compaction = @import("snapcompact_compaction.zig");
const compaction_strategy = @import("../../config/compaction_strategy.zig");
const snapcompact_overflow = @import("../../config/snapcompact_overflow.zig");
const configured_provider = @import("../../config/configured_provider.zig");
const code_action_runtime = @import("code_action.zig");
const side_agent = @import("../side_agent.zig");
const review_scope = @import("review_scope.zig");

const Allocator = std.mem.Allocator;

const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const TraceContext = otel.Context;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;

const http_error_detail_max_bytes: usize = 4096;
const assistant_prefill_recovery_prompt =
    "Continue from the preceding tool result.";
const assistant_tail_continuation_prompt = code_action_runtime.continuation_prompt;
const repeated_terminal_validation_notice =
    "Repeated shell validation failures stopped the tool loop. The invalid shell calls were not executed and produced no shell effect.";
const repeated_malformed_arguments_notice =
    "Repeated malformed tool arguments stopped the agent loop. The invalid calls were not executed. Continue with a follow-up prompt if needed.";
const computer_use_guidance =
    \\## Computer use
    \\Observe before coordinate input and after state changes. Prefer scene element ids (`s<snapshot>:<index>`) and scene data over pixels whenever perception is ok; request `image:true` or `view` only when perception is unavailable or non-text visuals matter.
    \\Windows virtual desktops target input at a window and have no foreground focus.
    \\Continue long interactions until the user's objective is met or genuinely blocked.
;
const visual_guidance =
    \\## Visual tool
    \\Prefer `visual` over long prose or ASCII tables when explaining structure, flows, architecture, metrics, benchmarks, formulas, or structured data. Do not write PNG/HTML files or matplotlib scripts unless asked for saved files. Skip visuals for trivial one-line answers.
    \\For multi-section visual replies interleaved with prose in a single turn, you may also emit `<reirin-visual id="..." title="..." mode="interactive">{"scene":...}</reirin-visual>` blocks inline; use `ctx.shared`/`ctx.setShared` for cross-visual state, `tick_ms` for live animations, `math` for LaTeX formulas, `progress` for progress bars, and `aspect_ratio` on `image` nodes.
;
const Config = runtime_config.Config;
const LifecycleContext = runtime_lifecycle.LifecycleContext;
const PreparedToolCall = runtime_lifecycle.PreparedToolCall;
const TurnFinalizationGuard = runtime_finalization.TurnFinalizationGuard;
const PromptFinishTrace = runtime_finalization.PromptFinishTrace;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

fn take_steering_boundary(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const take = deps.take_steering_boundary orelse
        return if (kind == .cancelled) .interrupt else .none;
    return take(deps.ctx, arena, turn_id, kind);
}

/// A handoff ends the turn so the queued prompt can run as its own turn.
/// Persist the interruption exactly once and report the finish reason.
fn finish_steering_handoff(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    completed_tool_names: [][]u8,
    interrupted_persisted: *bool,
    step_ctx: TraceContext,
    within_turn_suffix: []const ChatMessage,
    stop_state: *CommonStopState,
    finish_trace: *PromptFinishTrace,
) !void {
    try runtime_interruption.persistInterruptedTurnOnce(
        deps,
        finalization,
        job,
        null,
        null,
        completed_tool_names,
        interrupted_persisted,
        step_ctx,
        within_turn_suffix,
        stop_state.retained_candidate,
        &stop_state.terminal_materializing,
    );
    finish_trace.finish("steering_handoff");
}

const SteeringBoundaryAction = enum {
    /// Nothing pending; the caller proceeds with its normal flow.
    none,
    /// Guidance was appended to the within-turn suffix; the caller must
    /// continue the turn so the model receives it.
    continued,
    /// The queued prompt cannot join this turn; the caller decides the
    /// outcome (mid-turn sites finish the turn for a handoff; terminal sites
    /// finish normally and let the prompt run as the next turn).
    handoff,
};

/// Observes one steering boundary and drains any guidance into the
/// within-turn suffix. Handoff is only classified here; finishing the turn is
/// the caller's decision.
fn observe_steering_boundary(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    result_alloc: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    turn_id: u64,
    origin: runtime_config.TurnOrigin,
    kind: worker_runtime.SteeringBoundaryKind,
) !SteeringBoundaryAction {
    const boundary = try take_steering_boundary(deps, result_alloc, turn_id, kind);
    switch (boundary) {
        .continue_turn => |guidance| {
            try append_steering_guidance(arena, within_turn_suffix, guidance, origin);
            return .continued;
        },
        .follow_up => |messages| {
            std.debug.assert(kind == .finalizing);
            try append_follow_up_input(arena, within_turn_suffix, messages, origin);
            return .continued;
        },
        .handoff => return .handoff,
        .none, .interrupt => return .none,
    }
}

fn append_steering_guidance(
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    guidance: []const types.UserTurn,
    origin: runtime_config.TurnOrigin,
) !void {
    for (guidance) |turn| {
        var message: ChatMessage = if (origin == .root)
            try runtime_execution_memory.rootUserSteeringMessage(arena, turn.text)
        else
            .{ .role = .user, .content = try runtime_execution_memory.parentSteeringMessage(arena, turn.text), .created_at_ms = io_mod.milliTimestamp() };
        errdefer mem_utils.free(arena, message.content.?);
        // The drained turn may live in the resettable request overlay; suffix
        // metadata must survive every later model/tool boundary in this turn.
        message.presentation_id = if (turn.presentation_id) |id| try mem_utils.dupe(arena, id) else null;
        errdefer if (message.presentation_id) |id| mem_utils.free(arena, id);
        try within_turn_suffix.append(arena, message);
    }
}

fn append_follow_up_input(
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    messages: []const types.UserTurn,
    origin: runtime_config.TurnOrigin,
) !void {
    for (messages) |turn| {
        var message: ChatMessage = if (origin == .root)
            try runtime_execution_memory.rootUserFollowUpMessage(arena, turn.text)
        else
            .{ .role = .user, .content = try mem_utils.dupe(arena, turn.text), .created_at_ms = io_mod.milliTimestamp(), .restored_steering = true };
        errdefer mem_utils.free(arena, message.content.?);
        message.presentation_id = if (turn.presentation_id) |id| try mem_utils.dupe(arena, id) else null;
        errdefer if (message.presentation_id) |id| mem_utils.free(arena, id);
        try within_turn_suffix.append(arena, message);
    }
}

test "steering and follow-up suffix identities outlive a recycled request overlay" {
    const alloc = std.testing.allocator;
    for ([_]runtime_config.TurnOrigin{ .root, .subagent }) |origin| {
        for ([_]bool{ false, true }) |follow_up| {
            var turn_arena = std.heap.ArenaAllocator.init(alloc);
            defer turn_arena.deinit();
            var overlay_arena = std.heap.ArenaAllocator.init(alloc);
            defer overlay_arena.deinit();
            const expected_id = "draft:retained-boundary";
            const expected_text = "exact consumed input";
            const source = try overlay_arena.allocator().alloc(u8, 128);
            @memcpy(source[0..expected_id.len], expected_id);
            @memcpy(source[expected_id.len..][0..expected_text.len], expected_text);
            const input = [_]types.UserTurn{.{
                .text = source[expected_id.len..][0..expected_text.len],
                .presentation_id = source[0..expected_id.len],
            }};
            var suffix: std.ArrayList(ChatMessage) = .empty;
            if (follow_up) {
                try append_follow_up_input(turn_arena.allocator(), &suffix, &input, origin);
            } else {
                try append_steering_guidance(turn_arena.allocator(), &suffix, &input, origin);
            }
            try std.testing.expect(overlay_arena.reset(.retain_capacity));
            const recycled = try overlay_arena.allocator().alloc(u8, source.len);
            try std.testing.expect(recycled.ptr == source.ptr);
            @memset(recycled, 0);
            try std.testing.expectEqual(@as(usize, 1), suffix.items.len);
            try std.testing.expectEqualStrings(expected_id, suffix.items[0].presentation_id.?);
            try std.testing.expect(suffix.items[0].presentation_id.?.ptr != source.ptr);
            const execution = try runtime_execution_memory.buildExecutionMemory(turn_arena.allocator(), suffix.items);
            try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
            try std.testing.expectEqualStrings(expected_id, execution.steering[0].presentation_id.?);
            try std.testing.expectEqualStrings(expected_text, execution.steering[0].text);
            try std.testing.expectEqual(origin == .root, execution.steering[0].root_user_authority);
        }
    }
}

fn append_pending_steering_after_assistant(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    turn_id: u64,
    assistant_text: []const u8,
    provider_replay: ?types.ProviderReplay,
    origin: runtime_config.TurnOrigin,
    boundary_kind: worker_runtime.SteeringBoundaryKind,
) !bool {
    const boundary = try take_steering_boundary(deps, arena, turn_id, boundary_kind);
    const guidance = switch (boundary) {
        .continue_turn, .follow_up => |messages| messages,
        .none, .handoff, .interrupt => return false,
    };

    try within_turn_suffix.append(arena, .{
        .role = .assistant,
        .content = assistant_text,
        .created_at_ms = io_mod.milliTimestamp(),
        .provider_replay = provider_replay,
    });
    if (boundary == .follow_up) {
        std.debug.assert(boundary_kind == .finalizing);
        try append_follow_up_input(arena, within_turn_suffix, guidance, origin);
    } else {
        try append_steering_guidance(arena, within_turn_suffix, guidance, origin);
    }
    return true;
}

fn request_union_schema_advertised(
    advertised_functions: []const model_tool_schema.FunctionSchema,
    tool_name: []const u8,
) bool {
    for (advertised_functions) |function| {
        if (!std.mem.eql(u8, function.name, tool_name)) continue;
        return model_tool_schema.isSingleRequiredObjectUnionField(
            function.input_schema,
            "request",
        );
    }
    return false;
}

/// True when the registry's own schema for `tool_name` is a single required
/// `request` union. Request-only history projection keys on this, which is
/// fixed for the session, rather than on one request's advertised tools.
fn registered_request_union_schema(registry: tool_dispatch.Registry, tool_name: []const u8) bool {
    const tool = registry.lookup(tool_name) orelse return false;
    return model_tool_schema.isSingleRequiredObjectUnionField(tool.model_schema.input_schema, "request");
}

fn terminal_action_is(object: std.json.ObjectMap, action_name: []const u8) bool {
    const action = object.get("action") orelse return false;
    return action == .string and std.mem.eql(u8, action.string, action_name);
}

fn terminal_lease_is_absent(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |text| tool_args.isNullPlaceholderText(text),
        else => false,
    };
}

fn elide_terminal_null_lease(object: *std.json.ObjectMap) void {
    const lease = object.get("lease") orelse return;
    if (!terminal_lease_is_absent(lease)) return;
    _ = object.orderedRemove("lease");
}

const TerminalModelPayloadMapping = struct {
    kind: []const u8,
    model_field: []const u8,
    internal_field: []const u8,
};

const terminal_model_payload_mappings = [_]TerminalModelPayloadMapping{
    .{ .kind = "text", .model_field = "text", .internal_field = "text" },
    .{ .kind = "keys", .model_field = "keys", .internal_field = "keys" },
    .{ .kind = "controls", .model_field = "controls", .internal_field = "controls" },
    .{ .kind = "paste", .model_field = "paste", .internal_field = "text" },
};

fn terminal_payload_mapping(
    wanted: []const u8,
    comptime field: enum { kind, model },
) ?TerminalModelPayloadMapping {
    for (terminal_model_payload_mappings) |mapping| {
        const candidate = switch (field) {
            .kind => mapping.kind,
            .model => mapping.model_field,
        };
        if (std.mem.eql(u8, candidate, wanted)) return mapping;
    }
    return null;
}

fn project_terminal_model_write(
    arena: Allocator,
    object: *std.json.ObjectMap,
) Allocator.Error!bool {
    if (!terminal_action_is(object.*, "write")) return false;
    elide_terminal_null_lease(object);
    if (object.get("lease") != null or object.get("input") != null) {
        return false;
    }
    const write = object.get("write") orelse return false;
    if (write != .object) return false;
    const kind = write.object.get("kind") orelse return false;
    if (kind != .string) return false;
    const mapping = terminal_payload_mapping(kind.string, .kind) orelse return false;
    const payload = write.object.get(mapping.internal_field) orelse return false;
    var input = std.json.Value{ .object = .empty };
    try input.object.put(arena, mapping.model_field, payload);
    try object.put(arena, "input", input);
    _ = object.orderedRemove("write");
    return true;
}

fn normalize_terminal_model_input(
    arena: Allocator,
    object: *std.json.ObjectMap,
) Allocator.Error!bool {
    if (!terminal_action_is(object.*, "write")) return false;
    elide_terminal_null_lease(object);
    if (object.get("write") != null or object.get("lease") != null) {
        return false;
    }
    const input = object.get("input") orelse return false;
    if (input != .object or input.object.count() != 1) return false;
    const input_key = input.object.keys()[0];
    const input_value = input.object.values()[0];
    const mapping = terminal_payload_mapping(input_key, .model) orelse return false;
    var write = std.json.Value{ .object = .empty };
    try write.object.put(arena, "kind", .{ .string = mapping.kind });
    try write.object.put(arena, mapping.internal_field, input_value);
    try object.put(arena, "write", write);
    _ = object.orderedRemove("input");
    return true;
}

fn projected_terminal_request_arguments(
    alloc: Allocator,
    arguments_json: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const arena = parsed.arena.allocator();
    if (parsed.value.object.count() == 1) {
        if (parsed.value.object.getPtr("request")) |request| {
            if (request.* == .object) {
                if (!try project_terminal_model_write(arena, &request.object)) {
                    return null;
                }
                var wrapped_out: std.Io.Writer.Allocating = .init(alloc);
                defer mem_utils.deinitWriter(&wrapped_out);
                std.json.Stringify.value(parsed.value, .{}, &wrapped_out.writer) catch
                    return error.OutOfMemory;
                return try wrapped_out.toOwnedSlice();
            }
        }
    }
    _ = try project_terminal_model_write(arena, &parsed.value.object);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    std.json.Stringify.value(.{ .request = parsed.value }, .{}, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn projected_read_tool_result_arguments(
    alloc: Allocator,
    arguments_json: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        arguments_json,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (parsed.value.object.count() == 1 and
        parsed.value.object.get("request") != null)
    {
        return null;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    std.json.Stringify.value(.{ .request = parsed.value }, .{}, &out.writer) catch
        return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// Per-turn terminal/subagent projection of the immutable history before the
/// current user. Mutable suffixes use the attempt arena.
/// Changed prefix text, calls, arguments, and replay outlive attempts in storage;
/// identifiers, images, and other metadata still borrow canonical turn history.
/// Registry, provider, and image catalog must stay fixed for the turn. Replacing
/// history requires a new compaction_count, even when its length is unchanged.
/// Policy/model changes also invalidate the prefix. Returned concatenations live
/// in the attempt arena and may borrow cache storage until its next invalidation.
const HistoryProjectionCache = struct {
    pub const Key = struct {
        selection: model_provider.ProviderSelection,
        compaction_count: usize,
        image_route: ImageRoute,
        image_input_support: model_capabilities.ImageInputSupport,

        fn eql(self: Key, other: Key) bool {
            return self.compaction_count == other.compaction_count and
                self.image_route == other.image_route and
                self.image_input_support == other.image_input_support and
                self.selection.provider.same_authority(other.selection.provider) and
                std.mem.eql(u8, self.selection.model, other.selection.model);
        }
    };

    pub const Projection = struct {
        messages: []const ChatMessage,
        terminal_changed: bool = false,
        subagent_changed: bool = false,

        fn changed(self: Projection) bool {
            return self.terminal_changed or self.subagent_changed;
        }
    };

    storage: std.heap.ArenaAllocator,
    key: ?Key = null,
    prefix: Projection = .{ .messages = &.{} },
    prefix_len: usize = 0,
    terminal_eligible: bool = false,
    subagent_eligible: bool = false,

    pub fn init(backing: Allocator) HistoryProjectionCache {
        return .{ .storage = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *HistoryProjectionCache) void {
        self.storage.deinit();
    }

    pub fn project(
        self: *HistoryProjectionCache,
        attempt_arena: Allocator,
        registry: tool_dispatch.Registry,
        terminal_eligible: bool,
        subagent_eligible: bool,
        before_look: []const ChatMessage,
        source: []const ChatMessage,
        current_user_index: usize,
        key: Key,
    ) !Projection {
        const prefix_len = projected_current_user_index(before_look, source, current_user_index);
        const reusable = if (self.key) |previous|
            previous.eql(key) and self.prefix_len == prefix_len and
                self.terminal_eligible == terminal_eligible and
                self.subagent_eligible == subagent_eligible
        else
            false;
        if (!reusable) {
            self.key = null;
            self.prefix = .{ .messages = &.{} };
            _ = self.storage.reset(.{ .retain_with_limit = 128 * 1024 });
            const prefix = try project_messages(attempt_arena, registry, terminal_eligible, subagent_eligible, source[0..prefix_len]);
            self.prefix = prefix;
            // An unchanged prefix can borrow the new attempt's source directly.
            self.prefix.messages = if (prefix.changed())
                try self.retain_messages(prefix.messages)
            else
                &.{};
            var retained_key = key;
            retained_key.selection.model = try mem_utils.dupe(self.storage.allocator(), key.selection.model);
            self.prefix_len = prefix_len;
            self.terminal_eligible = terminal_eligible;
            self.subagent_eligible = subagent_eligible;
            self.key = retained_key;
        }

        // The split is at a user message, never inside a tool exchange. Recovery,
        // steering, and response-language controls remain attempt-local suffixes.
        const suffix = try project_messages(attempt_arena, registry, terminal_eligible, subagent_eligible, source[prefix_len..]);
        var result = Projection{
            .messages = source,
            .terminal_changed = self.prefix.terminal_changed or suffix.terminal_changed,
            .subagent_changed = self.prefix.subagent_changed or suffix.subagent_changed,
        };
        if (!result.changed()) return result;
        const messages = try attempt_arena.alloc(ChatMessage, source.len);
        @memcpy(messages[0..prefix_len], if (self.prefix.changed()) self.prefix.messages else source[0..prefix_len]);
        @memcpy(messages[prefix_len..], suffix.messages);
        result.messages = messages;
        return result;
    }

    fn project_messages(
        arena: Allocator,
        registry: tool_dispatch.Registry,
        terminal_eligible: bool,
        subagent_eligible: bool,
        source: []const ChatMessage,
    ) !Projection {
        const terminal = if (terminal_eligible)
            try project_call_arguments(arena, registry, .terminal, projected_terminal_request_arguments, source)
        else
            source;
        const subagents = if (subagent_eligible)
            try project_call_arguments(arena, registry, .subagent, normalized_subagent_request_arguments, terminal)
        else
            terminal;
        return .{
            .messages = subagents,
            .terminal_changed = terminal.ptr != source.ptr,
            .subagent_changed = subagents.ptr != terminal.ptr,
        };
    }

    fn retain_messages(self: *HistoryProjectionCache, source: []const ChatMessage) Allocator.Error![]const ChatMessage {
        const alloc = self.storage.allocator();
        const messages = try alloc.dupe(ChatMessage, source);
        for (messages) |*message| {
            if (message.content) |content| message.content = try mem_utils.dupe(alloc, content);
            if (message.tool_calls.len != 0) {
                const calls = try alloc.dupe(ToolCall, message.tool_calls);
                for (calls) |*call| call.arguments_json = try mem_utils.dupe(alloc, call.arguments_json);
                message.tool_calls = calls;
            }
            if (message.provider_replay) |replay| message.provider_replay = try types.dupeProviderReplay(alloc, replay);
        }
        return messages;
    }

    fn projected_current_user_index(before: []const ChatMessage, after: []const ChatMessage, current_user_index: usize) usize {
        std.debug.assert(current_user_index < before.len and before[current_user_index].role == .user);
        if (before.len == after.len) return current_user_index;
        // Only native image routing removes look rows. It preserves all user messages in
        // order, even when multiple users borrow the same content pointer.
        std.debug.assert(after.len < before.len);
        var preceding_users: usize = 0;
        for (before[0..current_user_index]) |message| {
            if (message.role == .user) preceding_users += 1;
        }
        for (after, 0..) |message, index| {
            if (message.role != .user) continue;
            if (preceding_users == 0) return index;
            preceding_users -= 1;
        }
        unreachable;
    }
};

const ArgumentRewrite = *const fn (Allocator, []const u8) Allocator.Error!?[]u8;

/// Returns `calls` itself when no call of a registered `kind` tool changes.
/// Otherwise returns a copy whose changed calls carry `rewrite`'s arguments.
/// Everything new is allocated from `arena`.
fn rewrite_tool_call_arguments(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    kind: tool_dispatch.ExecutorKind,
    rewrite: ArgumentRewrite,
    calls: []const ToolCall,
) Allocator.Error![]const ToolCall {
    var rewritten: ?[]ToolCall = null;
    for (calls, 0..) |call, index| {
        if (call.argument_integrity != .valid) continue;
        const tool = registry.lookup(call.name) orelse continue;
        if (tool.executor_kind != kind) continue;
        const arguments_json = try rewrite(arena, call.arguments_json) orelse continue;
        if (rewritten == null) rewritten = try arena.dupe(ToolCall, calls);
        rewritten.?[index].arguments_json = arguments_json;
    }
    return rewritten orelse calls;
}

/// Returns `source` itself when no assistant call changes. Otherwise returns a
/// shallow copy in which only the changed assistant messages own new call arrays.
fn project_call_arguments(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    kind: tool_dispatch.ExecutorKind,
    rewrite: ArgumentRewrite,
    source: []const ChatMessage,
) Allocator.Error![]const ChatMessage {
    var projected: ?[]ChatMessage = null;
    for (source, 0..) |message, index| {
        if (message.role != .assistant) continue;
        const calls = try rewrite_tool_call_arguments(arena, registry, kind, rewrite, message.tool_calls);
        if (calls.ptr == message.tool_calls.ptr) continue;
        if (projected == null) projected = try arena.dupe(ChatMessage, source);
        projected.?[index].tool_calls = calls;
    }
    return projected orelse source;
}

/// Normalizes the model's own new calls to the stored request shapes. Each flag
/// is whether that tool's request wrapper was advertised for this attempt.
fn normalize_request_tool_calls(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    terminal_nested: bool,
    subagent_nested: bool,
    calls: []const ToolCall,
) Allocator.Error![]const ToolCall {
    const terminal = if (terminal_nested)
        try rewrite_tool_call_arguments(arena, registry, .terminal, normalized_terminal_request_arguments, calls)
    else
        calls;
    if (!subagent_nested) return terminal;
    return rewrite_tool_call_arguments(arena, registry, .subagent, normalized_subagent_request_arguments, terminal);
}

fn normalized_terminal_request_arguments(
    alloc: Allocator,
    arguments_json: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const wrapper = parsed.value.object.getPtr("request");
    const request = if (wrapper) |value| blk: {
        if (parsed.value.object.count() != 1 or value.* != .object) return null;
        break :blk value;
    } else &parsed.value;
    const field_count = request.object.count();
    const rewritten = try normalize_terminal_model_input(parsed.arena.allocator(), &request.object);
    // The normalizer can also remove a null lease without rewriting the payload.
    if (wrapper == null and !rewritten and request.object.count() == field_count) return null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    std.json.Stringify.value(request.*, .{}, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// Wraps a flat call of a known subagent action in the `request` object the
/// advertised schema nests it under.
fn normalized_subagent_request_arguments(
    alloc: Allocator,
    arguments_json: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object or parsed.value.object.contains("request")) return null;
    const action = parsed.value.object.get("action") orelse return null;
    const Action = @import("../../subagent/model_contract.zig").Action;
    if (action != .string or std.meta.stringToEnum(Action, action.string) == null) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    std.json.Stringify.value(.{ .request = parsed.value }, .{}, &out.writer) catch
        return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn agentShellWriteLeaseSessionId(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) Allocator.Error!?[]const u8 {
    const tool = registry.lookup(call.name) orelse return null;
    if (tool.executor_kind != .terminal or
        !std.mem.eql(u8, tool.name, "shell")) return null;
    var parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        alloc,
        call.arguments_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    if (parsed.object.get("request")) |request| {
        if (parsed.object.count() != 1 or request != .object) return null;
        parsed = request;
    }
    const action = parsed.object.get("action") orelse return null;
    if (action != .string or !std.mem.eql(u8, action.string, "write")) return null;
    const session_id = parsed.object.get("session_id") orelse return null;
    if (session_id != .string or session_id.string.len == 0) return null;
    return session_id.string;
}

fn projection_test_tool(name: []const u8, kind: tool_dispatch.ExecutorKind) tool_dispatch.Tool {
    return .{
        .name = name,
        .description = name,
        .model_schema = .{ .name = name, .description = name },
        .executor_kind = kind,
        .decode = undefined,
        .call = undefined,
        .reads_only_fn = undefined,
        .irreversible_fn = undefined,
    };
}

const HistoryProjectionTest = struct {
    const shell = projection_test_tool("shell", .terminal);
    const subagent = projection_test_tool("subagent", .subagent);
    const registry = tool_dispatch.Registry{ .tools = &.{ shell, subagent } };
    const selection = model_provider.ProviderSelection{
        .provider = model_provider.ProviderId.boundForTest("local"),
        .model = "test",
    };
    const key = HistoryProjectionCache.Key{
        .selection = selection,
        .compaction_count = 0,
        .image_route = .native,
        .image_input_support = .native,
    };

    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "older request" },
        .{ .role = .assistant, .provider_replay = .{ .source = selection, .parts_json = "original replay" }, .tool_calls = &.{
            .{ .id = "old-shell", .name = "shell", .arguments_json = "{\"action\":\"read\"}" },
            .{ .id = "old-subagent", .name = "subagent", .arguments_json = "{\"action\":\"run\",\"task\":\"work\"}" },
            .{ .id = "nested-shell", .name = "shell", .arguments_json = "{\"request\":{\"action\":\"write\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}}" },
        } },
        .{ .role = .tool, .tool_call_id = "old-shell", .tool_name = "shell", .content = "shell result" },
        .{ .role = .tool, .tool_call_id = "old-subagent", .tool_name = "subagent", .content = "subagent result" },
        .{ .role = .tool, .tool_call_id = "nested-shell", .tool_name = "shell", .content = "written", .tool_result_status = .success },
        .{ .role = .user, .content = "current request" },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "flat-shell", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\":\"}" },
            .{ .id = "nested-subagent", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"name\":\"worker\",\"message\":\"next\"}}" },
        } },
        .{ .role = .tool, .tool_call_id = "flat-shell", .tool_name = "shell", .content = "new shell result" },
        .{ .role = .tool, .tool_call_id = "nested-subagent", .tool_name = "subagent", .content = "{\"ok\":true,\"result\":\"delivered\",\"error_code\":null}" },
        .{ .role = .user, .content = "continue", .host_continuation = true },
    };
    const current_user_index = 5;

    fn expect_full_projection(alloc: Allocator, source: []const ChatMessage, actual: []const ChatMessage, terminal_eligible: bool, subagent_eligible: bool) !void {
        const expected = try HistoryProjectionCache.project_messages(alloc, registry, terminal_eligible, subagent_eligible, source);
        try std.testing.expectEqualDeep(expected.messages, actual);
    }
};

test "history projection cache matches full nested projection as suffix grows across attempt arenas" {
    var cache = HistoryProjectionCache.init(std.testing.allocator);
    defer cache.deinit();
    var prefix_content: ?[*]const u8 = null;
    var prefix_arguments: ?[*]const u8 = null;
    var prefix_replay: ?[*]const u8 = null;
    for ([_]usize{ 7, 9, 10 }) |length| {
        var attempt_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer attempt_state.deinit();
        const attempt = attempt_state.allocator();
        const source = try attempt.dupe(ChatMessage, HistoryProjectionTest.messages[0..length]);
        // look's fallback route similarly creates attempt-owned history text.
        source[0].content = try mem_utils.dupe(attempt, source[0].content.?);
        const projected = try cache.project(attempt, HistoryProjectionTest.registry, true, true, source, source, HistoryProjectionTest.current_user_index, HistoryProjectionTest.key);
        try HistoryProjectionTest.expect_full_projection(attempt, source, projected.messages, true, true);
        try std.testing.expect(projected.terminal_changed and projected.subagent_changed);
        try std.testing.expectEqualStrings("{\"request\":{\"action\":\"run\",\"command\":\":\"}}", projected.messages[6].tool_calls[0].arguments_json);
        if (prefix_content) |pointer| {
            try std.testing.expectEqual(pointer, projected.messages[0].content.?.ptr);
            try std.testing.expectEqual(prefix_arguments.?, projected.messages[1].tool_calls[0].arguments_json.ptr);
            try std.testing.expectEqual(prefix_replay.?, projected.messages[1].provider_replay.?.parts_json.ptr);
        } else {
            prefix_content = projected.messages[0].content.?.ptr;
            prefix_arguments = projected.messages[1].tool_calls[0].arguments_json.ptr;
            prefix_replay = projected.messages[1].provider_replay.?.parts_json.ptr;
        }
        try std.testing.expect(source[0].content.?.ptr != projected.messages[0].content.?.ptr);
        try std.testing.expectEqualStrings("{\"action\":\"run\",\"command\":\":\"}", source[6].tool_calls[0].arguments_json);
    }
}

test "history projection cache invalidates compaction and projection policy at unchanged prefix length" {
    var cache = HistoryProjectionCache.init(std.testing.allocator);
    defer cache.deinit();
    for (0..6) |step| {
        var attempt_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer attempt_state.deinit();
        const attempt = attempt_state.allocator();
        var source = HistoryProjectionTest.messages;
        var key = HistoryProjectionTest.key;
        if (step > 0) {
            key.compaction_count = 1;
            source[0].content = "compacted handoff";
            source[0].context_origin = .handoff;
        }
        if (step > 1) {
            key.image_route = .fallback;
            key.image_input_support = .non_native;
            source[0].content = "compacted handoff with image references";
        }
        if (step > 2) key.selection.model = "other-model";
        if (step > 3) key.image_input_support = .unknown;
        const eligible = step != 5;
        const projected = try cache.project(attempt, HistoryProjectionTest.registry, eligible, eligible, &source, &source, HistoryProjectionTest.current_user_index, key);
        try HistoryProjectionTest.expect_full_projection(attempt, &source, projected.messages, eligible, eligible);
        if (!eligible) {
            try std.testing.expect(!projected.terminal_changed and !projected.subagent_changed);
            try std.testing.expectEqual(source[0..].ptr, projected.messages.ptr);
        }
    }
}

test "history projection cache follows current user through native vision removals" {
    var cache = HistoryProjectionCache.init(std.testing.allocator);
    defer cache.deinit();
    const vision_calls = [_]ToolCall{.{ .id = "look", .name = "look", .arguments_json = "{}" }};
    const shell_calls = [_]ToolCall{.{ .id = "shell", .name = "shell", .arguments_json = "{\"action\":\"list\"}" }};
    const before = [_]ChatMessage{
        .{ .role = .user, .content = "repeated user content" },
        .{ .role = .assistant, .tool_calls = &vision_calls },
        .{ .role = .tool, .tool_call_id = "look", .tool_name = "look", .content = "old vision result" },
        .{ .role = .assistant, .tool_calls = &shell_calls },
        .{ .role = .tool, .tool_call_id = "shell", .tool_name = "shell", .content = "listed" },
        .{ .role = .user, .content = "repeated user content" },
        .{ .role = .assistant, .tool_calls = &vision_calls },
        .{ .role = .tool, .tool_call_id = "look", .tool_name = "look", .content = "new vision result" },
    };
    for ([_]usize{ 6, 8 }) |length| {
        var attempt_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer attempt_state.deinit();
        const attempt = attempt_state.allocator();
        const source = try runtime_look_contracts.project_native_messages(attempt, before[0..length], 5, agent_stream_provider.unavailable_provider, HistoryProjectionTest.selection);
        const projected = try cache.project(attempt, HistoryProjectionTest.registry, true, true, before[0..length], source, 5, HistoryProjectionTest.key);
        try HistoryProjectionTest.expect_full_projection(attempt, source, projected.messages, true, true);
        try std.testing.expectEqual(@as(usize, 4), projected.messages.len);
        try std.testing.expectEqualStrings("{\"request\":{\"action\":\"list\"}}", projected.messages[1].tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ChatRole.user, projected.messages[3].role);
    }
}

test "history projection cache cleans partial allocation failures" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            var cache = HistoryProjectionCache.init(alloc);
            defer cache.deinit();
            var attempt_state = std.heap.ArenaAllocator.init(alloc);
            defer attempt_state.deinit();
            _ = try cache.project(attempt_state.allocator(), HistoryProjectionTest.registry, true, true, &HistoryProjectionTest.messages, &HistoryProjectionTest.messages, HistoryProjectionTest.current_user_index, HistoryProjectionTest.key);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "request projection rewrites flat shell and subagent calls without changing source messages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var browser_terminal = HistoryProjectionTest.shell;
    browser_terminal.name = "browser_terminal";
    browser_terminal.executor_kind = .run_command;
    const tools = [_]tool_dispatch.Tool{ HistoryProjectionTest.shell, HistoryProjectionTest.subagent, browser_terminal };
    const registry = tool_dispatch.Registry{ .tools = &tools };

    const cases = [_]struct {
        id: []const u8,
        name: []const u8 = "shell",
        input: []const u8,
        expected: []const u8,
    }{
        .{ .id = "missing-action", .input = "{}", .expected = "{\"request\":{}}" },
        .{ .id = "null-action", .input = "{\"action\":null}", .expected = "{\"request\":{\"action\":null}}" },
        .{ .id = "non-string-action", .input = "{\"action\":7}", .expected = "{\"request\":{\"action\":7}}" },
        .{ .id = "unknown-action", .input = "{\"action\":\"unknown\"}", .expected = "{\"request\":{\"action\":\"unknown\"}}" },
        .{ .id = "valid-action", .input = "{\"action\":\"list\"}", .expected = "{\"request\":{\"action\":\"list\"}}" },
        .{ .id = "atomic-keys", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}", .expected = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}}" },
        .{ .id = "null-lease", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":null,\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}", .expected = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}}" },
        .{ .id = "textual-null-lease", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":\"null\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}", .expected = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}}" },
        .{ .id = "explicit-lease", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":\"use\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}", .expected = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":\"use\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}}" },
        .{ .id = "null-request", .input = "{\"request\":null}", .expected = "{\"request\":{\"request\":null}}" },
        .{ .id = "request-sibling", .input = "{\"request\":{\"action\":\"list\"},\"sibling\":true}", .expected = "{\"request\":{\"request\":{\"action\":\"list\"},\"sibling\":true}}" },
        .{ .id = "exact-wrapper", .input = "{\"request\":{\"action\":\"list\"}}", .expected = "{\"request\":{\"action\":\"list\"}}" },
        .{ .id = "non-object", .input = "[]", .expected = "[]" },
        .{ .id = "flat-subagent", .name = "subagent", .input = "{\"action\":\"run\",\"task\":\"work\"}", .expected = "{\"request\":{\"action\":\"run\",\"task\":\"work\"}}" },
        .{ .id = "unknown-subagent-action", .name = "subagent", .input = "{\"action\":\"bogus\"}", .expected = "{\"action\":\"bogus\"}" },
        .{ .id = "wrapped-subagent", .name = "subagent", .input = "{\"request\":{\"action\":\"run\",\"task\":\"work\"}}", .expected = "{\"request\":{\"action\":\"run\",\"task\":\"work\"}}" },
    };
    var calls: [cases.len + 3]ToolCall = undefined;
    for (cases, 0..) |case, index| {
        calls[index] = .{ .id = case.id, .name = case.name, .arguments_json = case.input };
    }
    calls[cases.len] = .{ .id = "malformed", .name = "shell", .arguments_json = "{", .argument_integrity = .malformed_json };
    calls[cases.len + 1] = .{ .id = "unknown-tool", .name = "missing", .arguments_json = "{}" };
    calls[cases.len + 2] = .{ .id = "other-executor", .name = "browser_terminal", .arguments_json = "{}" };
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "keep user message", .tool_calls = calls[0..1] },
        .{ .role = .assistant, .content = "assistant", .tool_calls = &calls, .provider_replay = .{ .source = HistoryProjectionTest.selection, .parts_json = "[]" } },
        .{ .role = .tool, .content = "keep result", .tool_call_id = "valid-action", .tool_name = "shell" },
    };

    const projected = try HistoryProjectionCache.project_messages(arena, registry, true, true, &messages);
    try std.testing.expect(projected.terminal_changed and projected.subagent_changed);
    try std.testing.expect(projected.messages.ptr != messages[0..].ptr);
    try std.testing.expectEqual(messages[0].tool_calls.ptr, projected.messages[0].tool_calls.ptr);
    try std.testing.expectEqualStrings("assistant", projected.messages[1].content.?);
    try std.testing.expectEqualStrings("[]", projected.messages[1].provider_replay.?.parts_json);
    try std.testing.expectEqualStrings("keep result", projected.messages[2].content.?);
    for (cases, 0..) |case, index| {
        try std.testing.expectEqualStrings(case.expected, projected.messages[1].tool_calls[index].arguments_json);
        try std.testing.expectEqualStrings(case.input, messages[1].tool_calls[index].arguments_json);
    }
    for (calls[cases.len..], cases.len..) |call, index| {
        try std.testing.expectEqual(call.arguments_json.ptr, projected.messages[1].tool_calls[index].arguments_json.ptr);
    }

    const idempotent = try HistoryProjectionCache.project_messages(arena, registry, true, true, projected.messages);
    try std.testing.expectEqual(projected.messages.ptr, idempotent.messages.ptr);
    const ineligible = try HistoryProjectionCache.project_messages(arena, registry, false, false, &messages);
    try std.testing.expectEqual(messages[0..].ptr, ineligible.messages.ptr);
}

test "read_tool_result request projection wraps flat calls once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]tool_dispatch.Tool{projection_test_tool("read_tool_result", .read_tool_result)};
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const calls = [_]ToolCall{
        .{ .id = "flat", .name = "read_tool_result", .arguments_json = "{\"handle\":\"flat.bin\",\"start_byte\":1,\"byte_count\":160}" },
        .{ .id = "nested", .name = "read_tool_result", .arguments_json = "{\"request\":{\"handle\":\"new.bin\",\"query\":\"needle\"}}" },
    };
    const messages = [_]ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};

    const projected = try project_call_arguments(arena, registry, .read_tool_result, projected_read_tool_result_arguments, &messages);
    try std.testing.expect(projected.ptr != messages[0..].ptr);
    try std.testing.expectEqualStrings("{\"request\":{\"handle\":\"flat.bin\",\"start_byte\":1,\"byte_count\":160}}", projected[0].tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings(calls[1].arguments_json, projected[0].tool_calls[1].arguments_json);
    try std.testing.expectEqualStrings("{\"handle\":\"flat.bin\",\"start_byte\":1,\"byte_count\":160}", messages[0].tool_calls[0].arguments_json);

    const idempotent = try project_call_arguments(arena, registry, .read_tool_result, projected_read_tool_result_arguments, projected);
    try std.testing.expectEqual(projected.ptr, idempotent.ptr);
}

test "request tool call normalization accepts flat and wrapped eligible native calls" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const native_tools = [_]tool_dispatch.Tool{ HistoryProjectionTest.shell, HistoryProjectionTest.subagent };
    const native = tool_dispatch.Registry{ .tools = &native_tools };
    var browser_shell = HistoryProjectionTest.shell;
    browser_shell.executor_kind = .run_command;
    const browser_tools = [_]tool_dispatch.Tool{browser_shell};
    const browser = tool_dispatch.Registry{ .tools = &browser_tools };

    const write_keys = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}";
    const cases = [_]struct {
        id: []const u8,
        name: []const u8 = "shell",
        input: []const u8,
        expected: ?[]const u8 = null,
        integrity: types.ToolArgumentIntegrity = .valid,
    }{
        .{ .id = "wrapped-exec", .input = "{\"request\":{\"action\":\"exec\",\"command\":\"printf ok\"}}", .expected = "{\"action\":\"exec\",\"command\":\"printf ok\"}" },
        .{ .id = "inferred-write", .input = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}}", .expected = write_keys },
        .{ .id = "null-lease", .input = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":null,\"input\":{\"keys\":[\"enter\"]}}}", .expected = write_keys },
        .{ .id = "textual-null-lease", .input = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":\"null\",\"input\":{\"keys\":[\"enter\"]}}}", .expected = write_keys },
        .{ .id = "ambiguous-input", .input = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"text\":\"x\",\"keys\":[\"enter\"]}}}", .expected = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"text\":\"x\",\"keys\":[\"enter\"]}}" },
        .{ .id = "extra-sibling", .input = "{\"request\":{\"action\":\"exec\",\"command\":\"true\"},\"extra\":true}" },
        .{ .id = "malformed", .input = "{", .integrity = .malformed_json },
        .{ .id = "flat-subagent", .name = "subagent", .input = "{\"action\":\"run\",\"task\":\"review\"}", .expected = "{\"request\":{\"action\":\"run\",\"task\":\"review\"}}" },
        .{ .id = "wrapped-subagent", .name = "subagent", .input = "{\"request\":{\"action\":\"run\",\"task\":\"canonical\"}}" },
        .{ .id = "flat-run", .input = "{\"action\":\"run\", \"command\":\"printf ok\"}" },
        .{ .id = "flat-write", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}", .expected = write_keys },
        .{ .id = "flat-null-lease", .input = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"lease\":null,\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}", .expected = write_keys },
        .{ .id = "other-tool", .name = "read_file", .input = "{\"path\":\"README.md\"}" },
    };
    var calls: [cases.len]ToolCall = undefined;
    for (cases, 0..) |case, index| {
        calls[index] = .{ .id = case.id, .name = case.name, .arguments_json = case.input, .argument_integrity = case.integrity };
    }
    calls[0].provisional_id = "provisional-terminal";
    calls[0].provider_result = "provider-result";
    calls[0].provenance = .provider_executed;

    const normalized = try normalize_request_tool_calls(arena, native, true, true, &calls);
    for (cases, 0..) |case, index| {
        try std.testing.expectEqualStrings(case.expected orelse case.input, normalized[index].arguments_json);
        if (case.expected == null) try std.testing.expectEqual(calls[index].arguments_json.ptr, normalized[index].arguments_json.ptr);
    }
    try std.testing.expectEqualStrings("provisional-terminal", normalized[0].provisional_id.?);
    try std.testing.expectEqualStrings("provider-result", normalized[0].provider_result.?);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, normalized[0].provenance);

    const ineligible = try normalize_request_tool_calls(arena, native, false, false, &calls);
    try std.testing.expectEqual(calls[0..].ptr, ineligible.ptr);
    const terminal_only = try normalize_request_tool_calls(arena, native, true, false, &calls);
    try std.testing.expectEqualStrings(calls[7].arguments_json, terminal_only[7].arguments_json);
    const other_executor = try normalize_request_tool_calls(arena, browser, true, true, &calls);
    try std.testing.expectEqual(calls[0..].ptr, other_executor.ptr);
}

test "terminal inferred model input round trips every atomic write payload" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        internal: []const u8,
        model: []const u8,
    }{
        .{
            .internal = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"text\",\"text\":\"hello\"}}",
            .model = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"text\":\"hello\"}}}",
        },
        .{
            .internal = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"keys\",\"keys\":[\"enter\"]}}",
            .model = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"keys\":[\"enter\"]}}}",
        },
        .{
            .internal = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"controls\",\"controls\":[108]}}",
            .model = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"controls\":[108]}}}",
        },
        .{
            .internal = "{\"action\":\"write\",\"session_id\":\"terminal-a\",\"write\":{\"kind\":\"paste\",\"text\":\"large\"}}",
            .model = "{\"request\":{\"action\":\"write\",\"session_id\":\"terminal-a\",\"input\":{\"paste\":\"large\"}}}",
        },
    };
    for (cases) |case| {
        const projected = (try projected_terminal_request_arguments(
            alloc,
            case.internal,
        )).?;
        defer alloc.free(projected);
        try std.testing.expectEqualStrings(case.model, projected);
        const normalized = (try normalized_terminal_request_arguments(
            alloc,
            projected,
        )).?;
        defer alloc.free(normalized);
        try std.testing.expectEqualStrings(case.internal, normalized);
    }
}

test "shell write lease tracking accepts flat and wrapped requests and ignores malformed arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{HistoryProjectionTest.shell} };
    const cases = [_]struct { arguments_json: []const u8, expected: ?[]const u8 = null }{
        .{
            .arguments_json = "{\"action\":\"write\",\"session_id\":\"shell-one\",\"input\":{\"kind\":\"text\",\"text\":\"input\"}}",
            .expected = "shell-one",
        },
        .{
            .arguments_json = "{\"request\":{\"action\":\"write\",\"session_id\":\"s1\",\"input\":{\"kind\":\"text\",\"text\":\"input\"}}}",
            .expected = "s1",
        },
        .{ .arguments_json = "{\"action\":" },
        .{ .arguments_json = "[]" },
        .{ .arguments_json = "{\"session_id\":\"s1\"}" },
        .{ .arguments_json = "{\"action\":null,\"session_id\":\"s1\"}" },
        .{ .arguments_json = "{\"action\":\"list\"}" },
        .{ .arguments_json = "{\"action\":\"write\"}" },
        .{ .arguments_json = "{\"action\":\"write\",\"session_id\":1}" },
        .{ .arguments_json = "{\"action\":\"write\",\"session_id\":\"\"}" },
        .{ .arguments_json = "{\"request\":null}" },
        .{ .arguments_json = "{\"request\":{\"action\":\"write\",\"session_id\":\"s1\"},\"action\":\"list\"}" },
    };
    for (cases) |case| {
        const session_id = try agentShellWriteLeaseSessionId(arena, registry, .{
            .id = "call",
            .name = "shell",
            .arguments_json = case.arguments_json,
        });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, session_id orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), session_id);
        }
    }
}

const LiveToolAuthorityResolution = union(enum) {
    resolved: runtime_deps.ResolvedLiveToolAuthority,
    tool_failure: []const u8,
};

fn resolveLiveToolAuthority(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    workspace_root: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
    target_override: ?[]const u8,
) !LiveToolAuthorityResolution {
    const provider = deps.live_tool_authority orelse unreachable;
    const target = target_override orelse
        deps.permission_target_for_call(
            deps.ctx,
            arena,
            call,
            advertised_dynamic_tool_names,
        ) catch |err| {
        const failure = (try tooling_tool_admission.permissionTargetResolutionFailureMessage(arena, call, err)) orelse return err;
        otel.event(.err, "permission", "live_authority_target_failure", .{}, "call_id={s} tool_name={s} err={s}", .{ call.id, call.name, @errorName(err) });
        return .{ .tool_failure = failure };
    };
    const command_call = try tooling_tool_admission.callUsesCommandAuthority(
        deps.tool_registry,
        arena,
        call,
    );
    const target_kind = if (command_call)
        tool_dispatch.PermissionTargetKind.command_cwd
    else if (deps.tool_registry.lookup(call.name)) |tool|
        tool.permission_target_kind
    else
        .none;
    return .{ .resolved = try provider.resolve(
        arena,
        call,
        workspace_root,
        target,
        target_kind,
    ) };
}

fn liveAuthorityRejectsExecution(
    resolved: runtime_deps.ResolvedLiveToolAuthority,
) bool {
    return resolved.decision == .deny or
        resolved.decision == .unavailable;
}

fn liveAuthorityUnavailable(
    resolved: runtime_deps.ResolvedLiveToolAuthority,
) bool {
    return resolved.decision == .unavailable;
}

fn permissionModeForAction(
    captured: types.PermissionMode,
    root_live: ?types.PermissionMode,
    child_live: ?types.PermissionMode,
) types.PermissionMode {
    return child_live orelse root_live orelse captured;
}

fn snapshotRootPermissionMode(deps: *const AgentRuntimeDeps) ?types.PermissionMode {
    const snapshot = deps.snapshot_root_permission_mode orelse return null;
    return snapshot(deps.ctx);
}

test "permission mode for action prefers child then live root then captured fallback" {
    const cases = [_]struct {
        captured: types.PermissionMode,
        root_live: ?types.PermissionMode,
        child_live: ?types.PermissionMode,
        expected: types.PermissionMode,
    }{
        .{ .captured = .ask, .root_live = null, .child_live = null, .expected = .ask },
        .{ .captured = .ask, .root_live = .auto, .child_live = null, .expected = .auto },
        .{ .captured = .auto, .root_live = .ask, .child_live = null, .expected = .ask },
        .{ .captured = .ask, .root_live = .auto, .child_live = .full_access, .expected = .full_access },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            permissionModeForAction(case.captured, case.root_live, case.child_live),
        );
    }
}

fn rejectPermissionForLiveAuthority(
    outcome: *command_admission.PermissionOutcome,
) void {
    outcome.decision = .policy_denied;
    outcome.denial_reason = .policy_denied;
    outcome.execution_authority = null;
    outcome.feedback = null;
    outcome.human_approval = .none;
}

const PreparationClassifierContext = struct {
    deps: *const AgentRuntimeDeps,
};

fn prepareSkillCall(deps: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall, locations: ?*const skill_contract.Locations, banned_names: []const []const u8) !?skill_contract.CallPreparation {
    if (call.native != null) return null;
    const tool = deps.tool_registry.lookup(call.name) orelse return null;
    if (tool.prepare_skill_call_fn == null) return null;
    const prepare = deps.prepare_skill_call orelse return null;
    const preparation: skill_contract.CallPreparation = prepare(deps.ctx, arena, call, locations) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => .{ .failure = .{ .model_output = try std.fmt.allocPrint(arena, "skill failed: {s}", .{@errorName(err)}) } },
    };
    errdefer skill_invocation.freeCallPreparation(arena, preparation);
    const references: skill_runtime.ExplicitSkillReferences = .{ .banned_names = banned_names };
    if (preparation == .selected and references.isBanned(preparation.selected.skill.name)) {
        const output = try std.fmt.allocPrint(arena, "user disallowed skill {s} for this request", .{preparation.selected.skill.name});
        skill_invocation.freeCallPreparation(arena, preparation);
        return .{ .failure = .{ .model_output = output } };
    }
    return preparation;
}

fn skillPreparationFailure(arena: Allocator, output: skill_contract.ExecuteOutput) !ToolExecutionResult {
    var notices: [2][]const u8 = undefined;
    var count: usize = 0;
    if (output.notice) |notice| {
        notices[count] = notice;
        count += 1;
    }
    return .{
        .status = .failure,
        .model_output = output.model_output,
        .context_notices = try arena.dupe([]const u8, notices[0..count]),
        .skill_discovery_notices = if (output.diagnostic_notice) |text| try arena.dupe(skill_contract.DiscoveryNotice, &.{.{ .canonical_text = text, .diagnostics = output.diagnostics }}) else &.{},
    };
}

fn preparationExecutionStatus(status: runtime_tool_contracts.ToolExecutionStatus) tool_preparation.ToolStatus {
    return switch (status) {
        .success => .success,
        .failure => .failure,
    };
}

fn prepareNoIdempotentTerminal(_: ?*anyopaque, _: Allocator, _: ToolCall) anyerror!?tool_preparation.CallbackTerminal {
    return null;
}

fn prepareValidationTerminal(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    call: ToolCall,
) anyerror!?tool_preparation.CallbackTerminal {
    const ctx: *PreparationClassifierContext = @ptrCast(@alignCast(raw_ctx.?));
    const execution = try runtime_tool_admission.registeredToolValidationFailure(
        ctx.deps,
        alloc,
        call,
    ) orelse return null;
    return .{
        .model_output = @constCast(execution.model_output),
        .status = preparationExecutionStatus(execution.status),
    };
}

fn prepareAvailabilityTerminal(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    call: ToolCall,
) anyerror!?tool_preparation.CallbackTerminal {
    const ctx: *PreparationClassifierContext = @ptrCast(@alignCast(raw_ctx.?));
    const execution = try runtime_tool_admission.toolAvailabilityFailure(
        ctx.deps,
        alloc,
        call,
    ) orelse return null;
    return .{
        .model_output = @constCast(execution.model_output),
        .status = preparationExecutionStatus(execution.status),
    };
}

fn prepareDeferredDynamicCandidate(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    call: ToolCall,
) anyerror!bool {
    const ctx: *PreparationClassifierContext = @ptrCast(@alignCast(raw_ctx.?));
    const validate = ctx.deps.validate_tool_call orelse return false;
    return switch (try validate(ctx.deps.ctx, alloc, call)) {
        .not_registered => false,
        .valid => true,
        .failure => true,
    };
}

fn preparedTerminalModelOutput(
    alloc: Allocator,
    call: ToolCall,
    terminal: tool_preparation.Terminal,
) Allocator.Error![]const u8 {
    if (terminal.model_output) |model_output| return model_output;
    return switch (terminal.kind) {
        .unsupported => try std.fmt.allocPrint(
            alloc,
            "Unsupported tool: {s}",
            .{call.name},
        ),
        else => unreachable,
    };
}

noinline fn preparedCandidateClassificationComplete(
    candidate: tool_preparation.Candidate,
) bool {
    return candidate.kind != .legacy_target_resolution;
}

fn preparedFileMutationTargetMatches(
    maybe_preparation: ?*tool_preparation.Result,
    prepared: tooling_tool_admission.PreparedFileMutationCall,
) bool {
    const preparation = maybe_preparation orelse return false;
    return switch (preparation.*) {
        .terminal => false,
        .candidate => |candidate| candidate.kind == .registered and
            candidate.applicable_targets.len == 1 and
            candidate.applicable_targets[0].kind == .file and
            std.mem.eql(
                u8,
                candidate.applicable_targets[0].path,
                prepared.targetPath(),
            ),
    };
}

fn preparedCallApplicableTargetsFresh(
    arena: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    call: ToolCall,
    maybe_preparation: ?*tool_preparation.Result,
) Allocator.Error!bool {
    const preparation = maybe_preparation orelse return true;
    return switch (preparation.*) {
        .terminal => true,
        .candidate => |*candidate| tool_preparation.ordinaryApplicableTargetsFreshInScope(
            arena,
            call,
            deps.tool_registry,
            config.workspace_root,
            config.access_scope,
            candidate,
        ),
    };
}

fn parallelApplicableTargetsFresh(
    arena: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    calls: []const ToolCall,
    preparations: []?tool_preparation.Result,
) Allocator.Error!bool {
    for (calls, preparations) |call, *maybe_preparation| {
        if (maybe_preparation.*) |*preparation| {
            if (!try preparedCallApplicableTargetsFresh(
                arena,
                deps,
                config,
                call,
                preparation,
            )) return false;
        }
    }
    return true;
}

fn settleFailedContextGate(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    turn_id: u64,
    calls: []const ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
    original_error: anyerror,
) anyerror {
    var settlement_arena_state = std.heap.ArenaAllocator.init(provisional_alloc);
    defer mem_utils.deinit_arena(settlement_arena_state);
    const settlement_arena = settlement_arena_state.allocator();
    for (calls) |call| {
        _ = provisional_statuses.settleAdmittedCall(
            deps,
            provisional_alloc,
            settlement_arena,
            turn_id,
            call,
            "Failed",
            advertised_dynamic_tool_names,
        ) catch |settlement_error| {
            otel.log(
                .err,
                "tool",
                .{},
                "context gate provisional settlement failed call_id={s} original_err={s} settlement_err={s}",
                .{ call.id, @errorName(original_error), @errorName(settlement_error) },
            );
        };
    }
    return original_error;
}

pub const TestHooks = if (builtin.is_test) struct {
    pub var context_gate_commit: ?*const fn () Allocator.Error!void = null;
} else struct {};

fn commitSelectedContext(
    arena: Allocator,
    turn_id: u64,
    suffix_len: usize,
    context_delivery_state: *context_contract.DeliveryState,
    selected: *context_contract.ProviderContext,
) Allocator.Error!?ChatMessage {
    if (comptime builtin.is_test) {
        if (TestHooks.context_gate_commit) |hook| try hook();
    }
    // Selection borrows the batch scratch owner. Retain only the committed
    // content and delivery markers; notices were already published.
    var retained = selected.*;
    retained.content = null;
    retained.notices = &.{};
    retained = try retained.dupe(arena);
    defer retained.deinit(arena);
    const reminder: ?ChatMessage = if (selected.content) |content|
        runtime_agent.hostReminderMessage(
            .project_context,
            try std.fmt.allocPrint(arena, "project_context:discovered:{d}:{d}:{x}", .{ turn_id, suffix_len, std.hash.Wyhash.hash(0, content) }),
            try types.hostReminderText(arena, content),
        )
    else
        null;
    try context_delivery_state.commit(arena, &retained);
    return reminder;
}

fn candidateHasApplicableContextDelta(
    arena: Allocator,
    context_registry: context_contract.Registry,
    config: Config,
    context_delivery_state: *const context_contract.DeliveryState,
    candidate: tool_preparation.Candidate,
) !bool {
    switch (candidate.kind) {
        .advertised_dynamic, .deferred_dynamic, .legacy_target_resolution => return true,
        .registered => if (candidate.applicable_targets.len == 0) return false,
    }

    var selected = try context_registry.selectDefaultApplicableContext(arena, .{
        .workspace_root = config.workspace_root,
        .access_scope = config.access_scope,
        .targets = candidate.applicable_targets,
        .delivered_sources = context_delivery_state.delivered_sources.items,
        .evaluated_endpoints = context_delivery_state.evaluated_endpoints.items,
        .context_limits = config.context_limits,
    });
    defer selected.deinit(arena);
    return selected.content != null;
}

const ParentTurnDeliveryState = struct {
    acknowledgements: []const runtime_deps.ParentTurnDeliveryAck = &.{},
    acknowledged: bool = false,

    /// `possibly_sent` is the delivery-certainty boundary: successful requests
    /// cross it before their first body write, and failures after it are
    /// ambiguous. Acknowledging both prevents a duplicate delivery after a
    /// request may have reached the model. Definitely-unsent attempts stay
    /// pending; their reminders remain in the turn suffix byte-for-byte, and
    /// a later prepare of the same id is not appended again.
    fn observeGatewayDelivery(
        self: *ParentTurnDeliveryState,
        deps: *const AgentRuntimeDeps,
        arena: Allocator,
        delivery: runtime_gateway_step.DeliveryCertainty.State,
    ) void {
        if (self.acknowledged or
            self.acknowledgements.len == 0 or
            delivery == .definitely_unsent)
        {
            return;
        }
        const acknowledge = deps.acknowledge_parent_turn_context orelse return;
        acknowledge(deps.ctx, arena, self.acknowledgements);
        self.acknowledged = true;
    }
};

/// Returns the host runtime context to stamp onto the new user turn, or null
/// when it matches the latest stamp still visible in durable history. Volatile
/// facts stay out of provider instructions so the cached prompt prefix holds.
fn changedTurnRuntimeContext(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    history: []const HistoryTurn,
) !?[]const u8 {
    const produce = deps.turn_runtime_context orelse return null;
    const current = (try produce(deps.ctx, arena)) orelse return null;
    if (current.len == 0) return null;
    const previous = latestTurnRuntimeContext(history) orelse return current;
    return if (std.mem.eql(u8, previous, current)) null else current;
}

fn latestTurnRuntimeContext(history: []const HistoryTurn) ?[]const u8 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const stamp = switch (history[index]) {
            // A checkpoint may have summarized the last stamp away; restamp.
            .compacted_summary => return null,
            .assistant => |entry| entry.user.runtime_context,
            .interrupted => |entry| entry.user.runtime_context,
        };
        if (stamp) |value| return value;
    }
    return null;
}

/// Appends each pending child result or feedback receipt to the turn tail as
/// a `child_result` host reminder, persisted with the turn like any other
/// reminder. A delivery whose id is already in the suffix or in durable
/// history is not appended again (its earlier bytes stay where they were);
/// its acknowledgement still rides on this request, which carries it.
fn appendPreparedParentTurnContext(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    overlay_arena: Allocator,
    history: []const HistoryTurn,
    within_turn_suffix: *std.ArrayList(ChatMessage),
) !ParentTurnDeliveryState {
    const prepare = deps.prepare_parent_turn_context orelse return .{};
    const prepared = try prepare(deps.ctx, overlay_arena) orelse return .{};
    if (prepared.deliveries.len == 0) return .{};
    const acknowledgements = try overlay_arena.alloc(runtime_deps.ParentTurnDeliveryAck, prepared.deliveries.len);
    for (prepared.deliveries, acknowledgements) |delivery, *ack| {
        ack.* = delivery.ack;
        if (suffixCarriesReminder(within_turn_suffix.items, delivery.id) or
            historyCarriesReminder(history, delivery.id)) continue;
        try within_turn_suffix.append(arena, runtime_agent.hostReminderMessage(
            .child_result,
            try mem_utils.dupe(arena, delivery.id),
            try types.hostReminderText(arena, delivery.text),
        ));
    }
    return .{ .acknowledgements = acknowledgements };
}

fn suffixCarriesReminder(suffix: []const ChatMessage, id: []const u8) bool {
    for (suffix) |message| {
        const meta = message.host_reminder orelse continue;
        if (std.mem.eql(u8, meta.id, id)) return true;
    }
    return false;
}

fn historyCarriesReminder(history: []const HistoryTurn, id: []const u8) bool {
    for (history) |turn| {
        const steering = switch (turn) {
            .assistant => |entry| entry.execution.steering,
            .interrupted => |entry| entry.execution.steering,
            .compacted_summary => continue,
        };
        for (steering) |item| {
            const meta = item.host_reminder orelse continue;
            if (std.mem.eql(u8, meta.id, id)) return true;
        }
    }
    return false;
}

fn appendNotExecutedToolResult(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *runtime_tool_batch.StepBatchState,
    result_kind: []const u8,
) !void {
    _ = try provisional_statuses.settleAdmittedCall(
        deps,
        provisional_alloc,
        arena,
        turn_id,
        call,
        types.deferred_tool_result_output,
        advertised_dynamic_tool_names,
    );
    otel.event(
        .info,
        "tool",
        "execution_result",
        step_ctx,
        "call_id={s} name={s} result_kind={s} model_output_bytes={d}",
        .{ call.id, call.name, result_kind, types.deferred_tool_result_output.len },
    );
    try runtime_tool_batch.appendToolResultContent(
        arena,
        within_turn_suffix,
        completed_tool_names,
        batch,
        call,
        types.deferred_tool_result_output,
        null,
        .{
            .increment_total = false,
            .status = .failure,
        },
    );
}

fn appendContextDeferredToolResult(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    arena: Allocator,
    turn_id: u64,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *runtime_tool_batch.StepBatchState,
) !void {
    _ = try provisional_statuses.settleDeferredCall(
        deps,
        provisional_alloc,
        arena,
        turn_id,
        call,
        advertised_dynamic_tool_names,
    );
    otel.event(
        .info,
        "tool",
        "execution_result",
        step_ctx,
        "call_id={s} name={s} result_kind=context_deferred model_output_bytes={d}",
        .{ call.id, call.name, types.context_deferred_tool_result_output.len },
    );
    try runtime_tool_batch.appendToolResultContent(
        arena,
        within_turn_suffix,
        completed_tool_names,
        batch,
        call,
        types.context_deferred_tool_result_output,
        null,
        .{
            .increment_total = false,
            .status = .failure,
        },
    );
}

fn providerExecutedResult(call: ToolCall) Allocator.Error!?ToolExecutionResult {
    if (call.provenance != .provider_executed) return null;
    const provider_result = call.provider_result orelse return null;
    const provider_status = try runtime_execution_memory.classifyProviderExecutedResultStatus(
        provider_result,
    );
    return .{
        .status = if (provider_status == .success) .success else .failure,
        .model_output = provider_result,
        .inner_usage = if (runtime_tool_presentation.isProviderSearchAlias(call.name))
            .{ .web_search_requests = 1 }
        else
            null,
    };
}

fn reportProviderExecutedUsage(
    deps: *const AgentRuntimeDeps,
    calls: []const ToolCall,
) Allocator.Error!void {
    for (calls) |call| {
        const execution = try providerExecutedResult(call) orelse continue;
        runtime_parallel_execution.reportInnerToolUsage(deps, call.name, execution);
    }
}

fn hasToolResult(messages: []const ChatMessage, call_id: []const u8) bool {
    for (messages) |message| {
        if (message.role != .tool) continue;
        const existing = message.tool_call_id orelse continue;
        if (std.mem.eql(u8, existing, call_id)) return true;
    }
    return false;
}

fn appendProviderExecutedToolResult(
    deps: *const AgentRuntimeDeps,
    stream_ctx: *runtime_assistant_stream.StreamChunkContext,
    arena: Allocator,
    config: Config,
    turn_id: u64,
    call: ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *runtime_tool_batch.StepBatchState,
) !void {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const execution = try providerExecutedResult(call) orelse
        return error.MalformedProviderResultIdentity;
    const provider_result = execution.model_output;
    const provider_status = try runtime_execution_memory.classifyProviderExecutedResultStatus(
        provider_result,
    );
    const prepared = try runtime_execution_memory.dupePreparedResult(arena, try runtime_execution_memory.prepareToolExecutionOutput(scratch, config, call, execution, null));
    const safe_tool_output = prepared.model_output;
    const visible_id = stream_ctx.provisional_statuses.visibleId(call);
    const ProviderVisibleLifecycle = struct {
        call: ToolCall,
        status_started: bool,
    };
    var provider_visible_lifecycle: ?ProviderVisibleLifecycle = null;
    if (visible_id) |id| {
        var visible_call = call;
        visible_call.id = id;
        provider_visible_lifecycle = .{
            .call = visible_call,
            .status_started = true,
        };
    } else if (runtime_tool_presentation.isProviderSearchAlias(call.name)) {
        provider_visible_lifecycle = .{
            .call = call,
            .status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                deps,
                arena,
                step_ctx,
                stream_ctx.provisional_statuses.presentation_group_id,
                call,
                null,
                advertised_dynamic_tool_names,
            ),
        };
    }
    otel.event(
        .info,
        "tool",
        "execution_result",
        step_ctx,
        "call_id={s} name={s} result_kind=provider_executed model_output_bytes={d}",
        .{ call.id, call.name, safe_tool_output.len },
    );
    try runtime_tool_batch.appendToolResultContent(
        arena,
        within_turn_suffix,
        completed_tool_names,
        batch,
        call,
        safe_tool_output,
        prepared.memory,
        .{
            .increment_error = provider_status == .failure,
            .record_completion = provider_status == .success,
            .status = provider_status,
        },
    );
    if (provider_visible_lifecycle) |visible_lifecycle| {
        try runtime_tool_presentation.finishExecutedToolStatus(
            deps,
            arena,
            turn_id,
            visible_lifecycle.call,
            visible_lifecycle.status_started,
            null,
            execution,
            safe_tool_output,
            prepared.memory,
            null,
            advertised_dynamic_tool_names,
        );
    }
}

fn materializeConfirmedProviderTools(
    deps: *const AgentRuntimeDeps,
    stream_ctx: *runtime_assistant_stream.StreamChunkContext,
    arena: Allocator,
    config: Config,
    turn_id: u64,
    completion: types.ModelCompletion,
    selection: model_provider.ProviderSelection,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
) !void {
    if (completion.tool_calls.len == 0) return;
    switch (types.authoritativeToolAdmission(completion)) {
        .admitted => {},
        else => return,
    }

    var novel_count: usize = 0;
    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and
            !hasToolResult(within_turn_suffix.items, call.id)) novel_count += 1;
    }
    if (novel_count == 0) return;

    const novel_calls = try arena.alloc(ToolCall, novel_count);
    var novel_index: usize = 0;
    for (completion.tool_calls) |call| {
        if (call.provenance != .provider_executed or
            hasToolResult(within_turn_suffix.items, call.id)) continue;
        novel_calls[novel_index] = call;
        novel_index += 1;
    }
    try runtime_tool_batch.appendAssistantToolCallStep(
        arena,
        within_turn_suffix,
        null,
        novel_calls,
        try deps.agent_stream_provider.projectReplay(arena, if (completion.provider_state_json) |parts| .{ .source = selection, .parts_json = parts } else null, novel_calls, false, true),
    );
    var batch: runtime_tool_batch.StepBatchState = .{};
    try reportProviderExecutedUsage(deps, novel_calls);
    for (novel_calls) |call| {
        try appendProviderExecutedToolResult(
            deps,
            stream_ctx,
            arena,
            config,
            turn_id,
            call,
            advertised_dynamic_tool_names,
            step_ctx,
            within_turn_suffix,
            completed_tool_names,
            &batch,
        );
    }
    otel.event(
        .info,
        "agent",
        "provider_tool_recovery_materialized",
        step_ctx,
        "tool_call_count={d}",
        .{novel_calls.len},
    );
}

const FilteredProviderCalls = struct {
    calls: []const ToolCall,
    removed: usize,
};

fn filterMaterializedProviderCalls(
    arena: Allocator,
    messages: []const ChatMessage,
    calls: []const ToolCall,
) !FilteredProviderCalls {
    var keep_count: usize = 0;
    for (calls) |call| {
        if (call.provenance != .provider_executed or
            !hasToolResult(messages, call.id)) keep_count += 1;
    }
    if (keep_count == calls.len) return .{ .calls = calls, .removed = 0 };
    const filtered = try arena.alloc(ToolCall, keep_count);
    var index: usize = 0;
    for (calls) |call| {
        if (call.provenance == .provider_executed and
            hasToolResult(messages, call.id)) continue;
        filtered[index] = call;
        index += 1;
    }
    return .{ .calls = filtered, .removed = calls.len - keep_count };
}

fn finishPendingParallelCancelled(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    arena: Allocator,
    config: Config,
    turn_id: u64,
    calls: []const ToolCall,
    results: []const ?ToolExecutionResult,
    status_started: []const bool,
    status_terminalized: []const bool,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    for (calls, results, status_started, status_terminalized) |call, result, started, terminalized| {
        if (terminalized) continue;
        var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer mem_utils.deinit_arena(scratch_state);
        const scratch = scratch_state.allocator();
        if (result) |execution| {
            var prepared = try runtime_execution_memory.prepareToolExecutionOutput(scratch, config, call, execution, null);
            runtime_execution_memory.applyToolResultMemory(
                &prepared.memory,
                execution.tool_result_memory,
            );
            try runtime_execution_memory.retainToolImages(scratch, config, call, &prepared);
            _ = try provisional_statuses.finishExecutedCall(
                deps,
                provisional_alloc,
                scratch,
                turn_id,
                call,
                started,
                null,
                execution,
                prepared.model_output,
                prepared.memory,
                null,
                advertised_dynamic_tool_names,
            );
            continue;
        }
        _ = try provisional_statuses.finishDeniedCall(
            deps,
            provisional_alloc,
            arena,
            turn_id,
            call,
            started,
            null,
            "Cancelled",
            advertised_dynamic_tool_names,
        );
    }
}

fn finishPreparedCallsOnCancellation(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    arena: Allocator,
    config: Config,
    turn_id: u64,
    prepared_calls: []const PreparedToolCall,
    preparations: []const ?tool_preparation.Result,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    std.debug.assert(preparations.len == 0 or preparations.len == prepared_calls.len);

    const calls = try arena.alloc(ToolCall, prepared_calls.len);
    const results = try arena.alloc(?ToolExecutionResult, prepared_calls.len);
    @memset(results, null);
    for (prepared_calls, 0..) |prepared_call, i| {
        const call = prepared_call.call();
        calls[i] = call;
        switch (prepared_call) {
            .blocked => |blocked| {
                if (blocked.model_output) |model_output| {
                    results[i] = .{
                        .status = .failure,
                        .model_output = model_output,
                    };
                }
            },
            .provider_executed => {
                results[i] = try providerExecutedResult(call);
            },
            .ready => {
                if (preparations.len == 0) continue;
                const preparation = preparations[i] orelse continue;
                switch (preparation) {
                    .candidate => {},
                    .terminal => |terminal| {
                        results[i] = .{
                            .status = switch (terminal.status) {
                                .success => .success,
                                .failure => .failure,
                            },
                            .model_output = try preparedTerminalModelOutput(
                                arena,
                                call,
                                terminal,
                            ),
                        };
                    },
                }
            },
        }
    }

    const status_started = try arena.alloc(bool, prepared_calls.len);
    @memset(status_started, false);
    const status_terminalized = try arena.alloc(bool, prepared_calls.len);
    @memset(status_terminalized, false);
    try finishPendingParallelCancelled(
        deps,
        provisional_statuses,
        provisional_alloc,
        arena,
        config,
        turn_id,
        calls,
        results,
        status_started,
        status_terminalized,
        advertised_dynamic_tool_names,
    );
}

fn finishPendingCancelledCalls(
    deps: *const AgentRuntimeDeps,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    arena: Allocator,
    config: Config,
    turn_id: u64,
    calls: []const ToolCall,
    advertised_dynamic_tool_names: []const []const u8,
) !void {
    for (calls) |call| {
        var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer mem_utils.deinit_arena(scratch_state);
        const scratch = scratch_state.allocator();
        if (try providerExecutedResult(call)) |execution| {
            const prepared = try runtime_execution_memory.prepareToolExecutionOutput(scratch, config, call, execution, null);
            _ = try provisional_statuses.finishExecutedCall(
                deps,
                provisional_alloc,
                scratch,
                turn_id,
                call,
                false,
                null,
                execution,
                prepared.model_output,
                prepared.memory,
                null,
                advertised_dynamic_tool_names,
            );
            continue;
        }
        _ = try provisional_statuses.finishDeniedCall(
            deps,
            provisional_alloc,
            arena,
            turn_id,
            call,
            false,
            null,
            "Cancelled",
            advertised_dynamic_tool_names,
        );
    }
}

pub const CommonStopState = struct {
    retained_candidate: ?[]const u8 = null,
    latest_partial: ?[]const u8 = null,
    dispatched: bool = false,
    terminal_materializing: bool = false,
};

fn semanticAttemptLimit(max_provider_attempts: usize) usize {
    return if (max_provider_attempts == 0) 1 else max_provider_attempts;
}

fn completionContentBytes(completion: types.ModelCompletion) usize {
    return if (completion.content) |content| content.len else 0;
}

fn streamReplaySafe(
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
) bool {
    return stream_ctx.interruption_source_or("").len == 0 and !stream_ctx.saw_tool_start;
}

const continue_response_recovery_prompt =
    "The previous response was interrupted. Restart that response from the beginning using the completed tool results above. Do not repeat completed tool actions.";
const regenerate_tool_recovery_prompt =
    "The previous response ended during an incomplete tool call. reirin did not execute that call. Recreate it only if it is still needed.";
const continue_after_confirmed_tool_recovery_prompt =
    "Continue from the confirmed tool result above without repeating the tool.";
const reconcile_tool_recovery_prompt =
    "Reconcile the available tool evidence above before continuing. Do not repeat the tool unless the evidence proves it is safe.";

fn appendRecoveryConversationContext(
    alloc: Allocator,
    messages: *std.ArrayList(ChatMessage),
    strategy: ?model_response_recovery.Strategy,
) !void {
    const selected = strategy orelse return;
    const prompt = switch (selected) {
        .retry_request, .pause, .stop, .wait_for_connectivity, .probe_liveness => return,
        .continue_response => continue_response_recovery_prompt,
        .regenerate_tool => regenerate_tool_recovery_prompt,
        .continue_after_confirmed_tool => continue_after_confirmed_tool_recovery_prompt,
        .reconcile_tool => reconcile_tool_recovery_prompt,
    };
    try messages.append(alloc, .{
        .role = .user,
        .content = prompt,
    });
}

test "recovery conversation context is chronological and system free" {
    const alloc = std.testing.allocator;

    {
        var messages: std.ArrayList(ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try messages.append(alloc, .{ .role = .user, .content = "request" });
        try appendRecoveryConversationContext(alloc, &messages, .retry_request);
        try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    }

    {
        var messages: std.ArrayList(ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try messages.append(alloc, .{ .role = .user, .content = "request" });
        try appendRecoveryConversationContext(alloc, &messages, .continue_response);
        try std.testing.expectEqual(@as(usize, 2), messages.items.len);
        try std.testing.expectEqual(types.ChatRole.user, messages.items[1].role);
        try std.testing.expectEqualStrings(continue_response_recovery_prompt, messages.items[1].content.?);
    }

    const prompted = [_]model_response_recovery.Strategy{
        .regenerate_tool,
        .continue_after_confirmed_tool,
        .reconcile_tool,
    };
    for (prompted) |strategy| {
        var messages: std.ArrayList(ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try messages.append(alloc, .{ .role = .user, .content = "request" });
        try appendRecoveryConversationContext(alloc, &messages, strategy);
        try std.testing.expectEqual(@as(usize, 2), messages.items.len);
        try std.testing.expectEqual(types.ChatRole.user, messages.items[1].role);
    }

    for ([_]model_response_recovery.Strategy{ .pause, .stop }) |strategy| {
        var messages: std.ArrayList(ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try messages.append(alloc, .{ .role = .user, .content = "request" });
        try appendRecoveryConversationContext(alloc, &messages, strategy);
        try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    }
}

const ProviderPromptProjection = struct {
    instructions: std.ArrayList(ChatMessage),
    messages: std.ArrayList(ChatMessage),
    current_user_index: usize,
};

fn build_provider_prompt_with_response_language_control(
    alloc: Allocator,
    stable_prefix: []const ChatMessage,
    ephemeral_overlay: []const ChatMessage,
    durable_history: []const ChatMessage,
    current_user_message: ChatMessage,
    within_turn_suffix: []const ChatMessage,
    origin: runtime_config.TurnOrigin,
    guide_response_language: bool,
    compaction_handoff: ?ChatMessage,
    compaction_history_tail: []const ChatMessage,
    compacted_suffix_len: usize,
    compacted_suffix_replay_strip_end: usize,
    protocol: ?configured_provider.Protocol,
) !ProviderPromptProjection {
    _ = origin;
    _ = guide_response_language;
    return buildProviderPromptForCompactionWindow(
        alloc,
        stable_prefix,
        ephemeral_overlay,
        durable_history,
        current_user_message,
        within_turn_suffix,
        compaction_handoff,
        compaction_history_tail,
        compacted_suffix_len,
        compacted_suffix_replay_strip_end,
        protocol,
    );
}

fn formatUserTurnContent(alloc: Allocator, user: types.UserTurn) ![]const u8 {
    if (!user.continuation) {
        if (user.runtime_context) |rc| {
            if (std.mem.startsWith(u8, rc, "<turn_context ")) {
                return std.mem.concat(alloc, u8, &.{ rc, "\n\n", user.text });
            }
        }
    }
    return types.userTurnMessageText(alloc, user);
}

fn prependTrailingCompactTurnContext(alloc: Allocator, messages: []ChatMessage) !void {
    const marker = "\n\n<turn_context ";
    for (messages) |*message| {
        if (message.role != .user or message.host_continuation) continue;
        const content = message.content orelse continue;
        const pos = std.mem.findLast(u8, content, marker) orelse continue;
        const suffix = content[pos + 2 ..];
        if (!std.mem.endsWith(u8, suffix, "/>") and !std.mem.endsWith(u8, suffix, "</runtime>")) continue;
        message.content = try std.mem.concat(alloc, u8, &.{ suffix, "\n\n", content[0..pos] });
    }
}

test "compact turn_context is prepended before user text and response_language_control is suppressed" {
    const alloc = std.testing.allocator;
    const compact = try formatUserTurnContent(alloc, .{
        .text = @constCast("Fix the bug"),
        .runtime_context = @constCast("<turn_context root=\"/app\" cwd=\"/app\"/>"),
    });
    defer alloc.free(compact);
    try std.testing.expectEqualStrings("<turn_context root=\"/app\" cwd=\"/app\"/>\n\nFix the bug", compact);

    const legacy = try formatUserTurnContent(alloc, .{
        .text = @constCast("Fix the bug"),
        .runtime_context = @constCast("<reirin-turn-context>\ngit_worktree: clean\n</reirin-turn-context>"),
    });
    defer alloc.free(legacy);
    try std.testing.expectEqualStrings("Fix the bug\n\n<reirin-turn-context>\ngit_worktree: clean\n</reirin-turn-context>", legacy);

    var projected = try build_provider_prompt_with_response_language_control(
        alloc,
        &.{.{ .role = .system, .content = "stable" }},
        &.{.{ .role = .system, .content = "overlay" }},
        &.{},
        .{ .role = .user, .content = compact },
        &.{},
        .root,
        true,
        null,
        &.{},
        0,
        0,
        null,
    );
    defer projected.instructions.deinit(alloc);
    defer projected.messages.deinit(alloc);
    for (projected.instructions.items) |msg| {
        try std.testing.expect(std.mem.find(u8, msg.content orelse "", "response_language_control") == null);
    }
}

test "compacted request keeps the pending user prompt after the handoff" {
    var projected = try build_provider_prompt_with_response_language_control(
        std.testing.allocator,
        &.{.{ .role = .system, .content = "stable" }},
        &.{.{ .role = .system, .content = "overlay" }},
        &.{.{ .role = .user, .content = "removed history" }},
        .{ .role = .user, .content = "pending prompt" },
        &.{
            .{ .role = .assistant, .content = "compacted suffix" },
            .{ .role = .tool, .content = "new suffix" },
        },
        .subagent,
        false,
        .{ .role = .user, .content = "handoff" },
        &.{.{ .role = .assistant, .content = "retained tail" }},
        1,
        1,
        null,
    );
    defer projected.instructions.deinit(std.testing.allocator);
    defer projected.messages.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), projected.instructions.items.len);
    try std.testing.expectEqualStrings("stable", projected.instructions.items[0].content.?);
    try std.testing.expectEqualStrings("overlay", projected.instructions.items[1].content.?);
    const expected = [_][]const u8{
        "handoff",
        "retained tail",
        "pending prompt",
        "new suffix",
    };
    try std.testing.expectEqual(expected.len, projected.messages.items.len);
    for (expected, projected.messages.items) |content, message| {
        try std.testing.expectEqualStrings(content, message.content.?);
    }
    try std.testing.expectEqual(@as(usize, 2), projected.current_user_index);
    try agent_stream_provider.validate_prompt_lanes(projected.instructions.items, projected.messages.items);
}

test "compaction boundary strips stale reasoning only on retained tail while preserving post-compaction and normal turns" {
    const alloc = std.testing.allocator;
    const provider_id = model_provider.ProviderId.boundForTest("local");
    const stale_cot = types.ProviderReplay{
        .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" },
        .parts_json = "{\"reasoning_content\":\"stale pre-compaction cot\",\"_tool_call_ids\":[\"call_pre\"]}",
    };
    const stale_replay_only = types.ProviderReplay{
        .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" },
        .parts_json = "{\"reasoning_content\":\"replay only draft\",\"_tool_call_ids\":[]}",
    };
    const opaque_replay = types.ProviderReplay{
        .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" },
        .parts_json = "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"sig\"}],\"_tool_call_ids\":[]}",
    };
    const post_cot = types.ProviderReplay{
        .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" },
        .parts_json = "{\"reasoning_content\":\"fresh post-compaction cot\",\"_tool_call_ids\":[\"call_post\"]}",
    };
    const encrypted_responses = types.ProviderReplay{
        .source = .{ .provider = provider_id, .model = "gpt-5.4" },
        .parts_json = "[{\"type\":\"reasoning\",\"encrypted_content\":\"enc_stale\"}]",
    };
    const pre_call = [_]ToolCall{.{ .id = "call_pre", .name = "read_file", .arguments_json = "{\"path\":\"a.zig\"}" }};
    const post_call = [_]ToolCall{.{ .id = "call_post", .name = "edit_file", .arguments_json = "{\"path\":\"a.zig\"}" }};

    const retained_history_tail = [_]ChatMessage{
        .{ .role = .assistant, .provider_replay = stale_replay_only },
        .{ .role = .assistant, .content = "retained answer", .tool_calls = &pre_call, .provider_replay = stale_cot },
        .{ .role = .tool, .tool_call_id = "call_pre", .content = "pre result" },
        .{ .role = .assistant, .content = "signed answer", .provider_replay = opaque_replay },
    };
    const within_turn_suffix = [_]ChatMessage{
        .{ .role = .assistant, .content = "compacted step", .provider_replay = stale_cot },
        .{ .role = .assistant, .tool_calls = &pre_call, .provider_replay = stale_cot },
        .{ .role = .tool, .tool_call_id = "call_pre", .content = "retained tool output" },
        .{ .role = .assistant, .tool_calls = &post_call, .provider_replay = post_cot },
        .{ .role = .tool, .tool_call_id = "call_post", .content = "post tool output" },
    };

    // 1. Compacted Chat Completions: strips stale CoT from retained history tail and
    // pre-compaction suffix [1..3), drops replay-only shell, preserves opaque signed
    // reasoning_details, visible text/tool calls, and post-compaction suffix [3..5).
    var compacted = try build_provider_prompt_with_response_language_control(
        alloc,
        &.{.{ .role = .system, .content = "stable" }},
        &.{},
        &.{},
        .{ .role = .user, .content = "task" },
        &within_turn_suffix,
        .root,
        false,
        .{ .role = .user, .content = "<context_handoff>summary</context_handoff>", .context_origin = .handoff },
        &retained_history_tail,
        1,
        3,
        .@"openai-chat-completions",
    );
    defer compacted.instructions.deinit(alloc);
    defer compacted.messages.deinit(alloc);

    // handoff (0) + 3 retained history msgs (replay-only dropped) -> current user at 4.
    try std.testing.expectEqual(@as(usize, 4), compacted.current_user_index);
    try std.testing.expectEqual(@as(usize, 9), compacted.messages.items.len);
    try std.testing.expect(compacted.messages.items[1].provider_replay == null);
    try std.testing.expectEqualStrings("retained answer", compacted.messages.items[1].content.?);
    try std.testing.expectEqualStrings("call_pre", compacted.messages.items[1].tool_calls[0].id);
    try std.testing.expect(compacted.messages.items[3].provider_replay != null);
    try std.testing.expectEqualStrings("task", compacted.messages.items[4].content.?);
    // Pre-compaction retained suffix tool step has stale reasoning stripped, call & result kept.
    try std.testing.expect(compacted.messages.items[5].provider_replay == null);
    try std.testing.expectEqualStrings("call_pre", compacted.messages.items[5].tool_calls[0].id);
    try std.testing.expectEqualStrings("retained tool output", compacted.messages.items[6].content.?);
    // Post-compaction active tool step keeps fresh reasoning_content intact.
    try std.testing.expect(compacted.messages.items[7].provider_replay != null);
    try std.testing.expectEqualStrings(post_cot.parts_json, compacted.messages.items[7].provider_replay.?.parts_json);
    // Canonical slices were never mutated.
    try std.testing.expect(retained_history_tail[1].provider_replay != null);
    try std.testing.expect(within_turn_suffix[1].provider_replay != null);

    // 2. Normal non-compacted turn (handoff == null) leaves all reasoning replay untouched.
    var normal = try build_provider_prompt_with_response_language_control(
        alloc,
        &.{.{ .role = .system, .content = "stable" }},
        &.{},
        &retained_history_tail,
        .{ .role = .user, .content = "task" },
        &within_turn_suffix,
        .root,
        false,
        null,
        &.{},
        0,
        0,
        .@"openai-chat-completions",
    );
    defer normal.instructions.deinit(alloc);
    defer normal.messages.deinit(alloc);
    try std.testing.expect(normal.messages.items[0].provider_replay != null);
    try std.testing.expect(normal.messages.items[1].provider_replay != null);
    try std.testing.expect(normal.messages.items[6].provider_replay != null);

    // 3. OpenAI Responses strips encrypted reasoning items on retained tail across compaction.
    const responses_tail = [_]ChatMessage{
        .{ .role = .assistant, .content = "resp tail", .tool_calls = &pre_call, .provider_replay = encrypted_responses },
    };
    const stripped_responses = try stripCompactionTailReplay(alloc, &responses_tail, responses_tail.len, .@"openai-responses");
    defer alloc.free(stripped_responses);
    try std.testing.expectEqual(@as(usize, 1), stripped_responses.len);
    try std.testing.expect(stripped_responses[0].provider_replay == null);
    try std.testing.expectEqualStrings("resp tail", stripped_responses[0].content.?);

    // 4. Anthropic Messages preserves signed thinking blocks on retained tool tail.
    const kept_anthropic = try stripCompactionTailReplay(alloc, &responses_tail, responses_tail.len, .@"anthropic-messages");
    try std.testing.expectEqual(responses_tail[0..].ptr, kept_anthropic.ptr);
    try std.testing.expect(kept_anthropic[0].provider_replay != null);
}

fn recoveryToolEvidence(
    completion: ?types.ModelCompletion,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
) model_response_recovery.ToolEvidence {
    if (completion) |value| {
        if (value.tool_calls.len > 0) {
            if (types.allToolCallsProviderExecuted(value.tool_calls)) {
                return switch (types.authoritativeToolAdmission(value)) {
                    .admitted => .confirmed,
                    else => .uncertain,
                };
            }
            return .uncertain;
        }
    }
    if (stream_ctx.saw_provider_tool_start) return .uncertain;
    if (stream_ctx.saw_tool_start) return .proven_unexecuted;
    return .none;
}

noinline fn effectiveRecoveryToolEvidence(
    preserved: model_response_recovery.ToolEvidence,
    completion: ?types.ModelCompletion,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
) model_response_recovery.ToolEvidence {
    const observed = recoveryToolEvidence(completion, stream_ctx);
    return if (observed == .none) preserved else observed;
}

fn restoredRecoveryCause(
    cause: types.ModelRecoveryCause,
) model_response_recovery.FailureCause {
    return switch (cause) {
        .network_interrupted => .transport_interrupted,
        .connectivity_lost => .connectivity_lost,
        .response_interrupted => .response_interrupted,
        .provider_stream_timeout => .provider_stream_timeout,
        .provider_unavailable => .provider_unavailable,
        .gateway_cutoff => .gateway_cutoff,
        .rate_limited => .rate_limited,
        .system_resumed => .system_resumed,
        .compaction_prepared => .compaction_prepared,
        .authentication => .authentication,
        .request_limit_reached => .request_limit_reached,
    };
}

fn restoredRecoveryToolEvidence(
    state: session_codec.RecoveryToolState,
) model_response_recovery.ToolEvidence {
    return switch (state) {
        .none => .none,
        .proven_unexecuted => .proven_unexecuted,
        .confirmed => .confirmed,
        .uncertain => .uncertain,
    };
}

fn restoredRecoveryStrategy(
    checkpoint: session_codec.RecoveryCheckpoint,
) ?model_response_recovery.Strategy {
    if (checkpoint.cause == .request_limit_reached) return null;
    return switch (checkpoint.tool_state) {
        .proven_unexecuted => .regenerate_tool,
        .confirmed => .continue_after_confirmed_tool,
        .uncertain => .reconcile_tool,
        .none => if (checkpoint.assistant_source.len > 0)
            .continue_response
        else
            .retry_request,
    };
}

fn restoredConsumedAttempts(
    checkpoint: session_codec.RecoveryCheckpoint,
) usize {
    return @min(
        checkpoint.max_provider_attempts,
        checkpoint.consumed_provider_attempts +|
            @intFromBool(checkpoint.outstanding_reservation),
    );
}

fn recoverySelectionChanged(
    checkpoint: session_codec.RecoveryCheckpoint,
    selected_provider: model_provider.ProviderId,
    selected_model: []const u8,
    selected_fast_mode: bool,
) bool {
    return !checkpoint.authority.provider.same_authority(selected_provider) or !std.mem.eql(
        u8,
        checkpoint.authority.model,
        selected_model,
    ) or checkpoint.requested_fast_mode != selected_fast_mode;
}

fn recoveryCredentialAuthorityMatches(
    checkpoint: session_codec.RecoveryCheckpoint,
    source: ?types.CredentialSource,
) bool {
    const expected_source = checkpoint.authority.credential_source orelse return false;
    const expected_identity = checkpoint.authority.credential_identity orelse return false;
    const current_source = source orelse return false;
    if (current_source != expected_source) return false;
    const current_identity = credential_authority.derive(current_source);
    return expected_identity.eql(current_identity);
}

fn shouldRejectRecoveryAuthority(
    checkpoint: session_codec.RecoveryCheckpoint,
    source: ?types.CredentialSource,
) bool {
    const provider_may_have_received_request = checkpoint.outstanding_reservation or
        checkpoint.consumed_provider_attempts > 0;
    return provider_may_have_received_request and !recoveryCredentialAuthorityMatches(
        checkpoint,
        source,
    );
}

test "potentially sent recovery rejects missing or changed credential authority" {
    const identity = credential_authority.derive(.configured);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("continue") },
        .assistant_source = @constCast("partial"),
        .cause = .response_interrupted,
        .action = .continuing_response,
        .authority = .{
            .provider = model_provider.ProviderId.boundForTest("remote"),
            .model = @constCast("gpt-5.4"),
            .credential_source = .configured,
            .credential_identity = identity,
        },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    try std.testing.expect(!shouldRejectRecoveryAuthority(checkpoint, .configured));
    try std.testing.expect(shouldRejectRecoveryAuthority(checkpoint, .host_managed));
    try std.testing.expect(shouldRejectRecoveryAuthority(checkpoint, null));

    var missing_credential = checkpoint;
    missing_credential.authority.credential_source = null;
    missing_credential.authority.credential_identity = null;
    try std.testing.expect(shouldRejectRecoveryAuthority(missing_credential, .configured));
    missing_credential.consumed_provider_attempts = 0;
    try std.testing.expect(!shouldRejectRecoveryAuthority(missing_credential, .configured));
}

test "reserved recovery rejects changed credential identity before any attempt settles" {
    var checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("continue") },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{
            .provider = model_provider.ProviderId.boundForTest("remote"),
            .model = @constCast("model"),
            .credential_source = .configured,
            .credential_identity = credential_authority.derive(.configured),
        },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 1,
        .consumed_provider_attempts = 0,
        .outstanding_reservation = true,
    };
    try std.testing.expect(!shouldRejectRecoveryAuthority(checkpoint, .configured));
    try std.testing.expect(shouldRejectRecoveryAuthority(checkpoint, null));
    checkpoint.authority.credential_identity.?.bytes[0] ^= 1;
    try std.testing.expect(shouldRejectRecoveryAuthority(checkpoint, .configured));
    checkpoint.outstanding_reservation = false;
    try std.testing.expect(!shouldRejectRecoveryAuthority(checkpoint, .configured));
}

fn checkpointCause(
    cause: model_response_recovery.FailureCause,
) types.ModelRecoveryCause {
    return switch (cause) {
        .transport_interrupted => .network_interrupted,
        .connectivity_lost => .connectivity_lost,
        .response_interrupted => .response_interrupted,
        .provider_stream_timeout => .provider_stream_timeout,
        .provider_unavailable => .provider_unavailable,
        .gateway_cutoff => .gateway_cutoff,
        .rate_limited => .rate_limited,
        .system_resumed => .system_resumed,
        .compaction_prepared => .compaction_prepared,
        .authentication => .authentication,
        .request_limit_reached => .request_limit_reached,
        .content_filter => .provider_unavailable,
    };
}

fn checkpointAction(
    strategy: ?model_response_recovery.Strategy,
) types.ModelRecoveryAction {
    return switch (strategy orelse .retry_request) {
        .retry_request => .retrying_request,
        .continue_response => .continuing_response,
        .regenerate_tool => .regenerating_tool,
        .continue_after_confirmed_tool => .continuing_after_tool,
        .reconcile_tool => .reconciling_tool,
        .wait_for_connectivity => .waiting_for_connectivity,
        .probe_liveness => .checking_liveness,
        .pause, .stop => .paused,
    };
}

fn checkpointToolState(
    evidence: model_response_recovery.ToolEvidence,
) session_codec.RecoveryToolState {
    return switch (evidence) {
        .none => .none,
        .proven_unexecuted => .proven_unexecuted,
        .confirmed => .confirmed,
        .uncertain => .uncertain,
    };
}

fn recoveryRequiredAction(
    action: model_response_recovery.RequiredAction,
) types.ModelRecoveryRequiredAction {
    return switch (action) {
        .none => .none,
        .continue_later => .continue_later,
        .inspect_uncertain_tool => .inspect_uncertain_tool,
        .change_request => .change_request,
        .surface_stall => .surface_stall,
    };
}

noinline fn pausedRequiredAction(
    evidence: model_response_recovery.ToolEvidence,
) types.ModelRecoveryRequiredAction {
    return if (evidence == .uncertain)
        .inspect_uncertain_tool
    else
        .continue_later;
}

fn persistRecoveryCheckpoint(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    assistant_source: []const u8,
    route_model: []const u8,
    requested_fast_mode: bool,
    fast_mode: bool,
    attempt_limit: usize,
    consumed_attempts: usize,
    outstanding_reservation: bool,
    cause: model_response_recovery.FailureCause,
    strategy: ?model_response_recovery.Strategy,
    tool_evidence: model_response_recovery.ToolEvidence,
    trace_ctx: TraceContext,
) !void {
    const effect = deps.recovery_checkpoint orelse return;
    // Every sink copies or serializes the borrowed checkpoint synchronously.
    // Retaining these full-history reconstructions in the turn arena is quadratic.
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch);
    const arena = scratch.allocator();
    const execution = try runtime_execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try effect.set(deps.ctx, .{
        .turn_id = job.turn_id,
        .user = job.borrowedUserTurn(),
        .assistant_source = @constCast(assistant_source),
        .execution = try finalization.checkpointExecution(arena, execution),
        .cause = checkpointCause(cause),
        .action = checkpointAction(strategy),
        .tool_state = checkpointToolState(tool_evidence),
        .authority = .{
            .provider = job.provider,
            .model = @constCast(route_model),
            .credential_source = job.credential_source,
            .credential_identity = if (job.credential_source) |source|
                credential_authority.derive(source)
            else
                null,
        },
        .requested_fast_mode = requested_fast_mode,
        .fast_mode = fast_mode,
        .max_provider_attempts = attempt_limit,
        .consumed_provider_attempts = consumed_attempts,
        .outstanding_reservation = outstanding_reservation,
        .skill_bindings = job.skill_bindings,
        .skill_ambiguities = job.skill_ambiguities,
        .skill_selection_captured = job.skill_selection_captured,
    });
    finalization.recovery_checkpoint = .{
        .suffix_len = current_turn_messages.len,
        .consumed_attempts = consumed_attempts,
        .outstanding_reservation = outstanding_reservation,
        .cause = cause,
        .strategy = strategy,
        .tool_evidence = tool_evidence,
    };
    otel.event(
        .info,
        "agent",
        "recovery_checkpoint_set",
        trace_ctx,
        "provider_attempts={d}/{d} outstanding={s} cause={s} action={s}",
        .{
            consumed_attempts,
            attempt_limit,
            if (outstanding_reservation) "true" else "false",
            @tagName(cause),
            @tagName(strategy orelse .retry_request),
        },
    );
}

fn persist_compaction_source(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    route_model: []const u8,
    requested_fast_mode: bool,
    fast_mode: bool,
    attempt_limit: usize,
    consumed_attempts: usize,
    tool_evidence: model_response_recovery.ToolEvidence,
    trace_ctx: TraceContext,
) !void {
    const effect = deps.recovery_checkpoint orelse return;
    const execution = try runtime_execution_memory.buildExecutionMemory(arena, current_turn_messages);
    try effect.set(deps.ctx, .{
        .turn_id = job.turn_id,
        .user = job.borrowedUserTurn(),
        .assistant_source = @constCast(""),
        .execution = try finalization.checkpointExecution(arena, execution),
        .cause = .compaction_prepared,
        .action = if (tool_evidence == .confirmed) .continuing_after_tool else .retrying_request,
        .tool_state = checkpointToolState(tool_evidence),
        .authority = .{
            .provider = job.provider,
            .model = @constCast(route_model),
            .credential_source = job.credential_source,
            .credential_identity = if (job.credential_source) |source| credential_authority.derive(source) else null,
        },
        .requested_fast_mode = requested_fast_mode,
        .fast_mode = fast_mode,
        .max_provider_attempts = attempt_limit,
        .consumed_provider_attempts = consumed_attempts,
        .outstanding_reservation = false,
        .skill_bindings = job.skill_bindings,
        .skill_ambiguities = job.skill_ambiguities,
        .skill_selection_captured = job.skill_selection_captured,
    });
    finalization.recovery_checkpoint = .{
        .suffix_len = current_turn_messages.len,
        .consumed_attempts = consumed_attempts,
        .outstanding_reservation = false,
        .cause = .compaction_prepared,
        .strategy = if (tool_evidence == .confirmed) .continue_after_confirmed_tool else .retry_request,
        .tool_evidence = tool_evidence,
    };
    otel.event(.info, "context_compaction", "source_checkpointed", trace_ctx, "tool_steps={d} source_messages={d}", .{ execution.tool_steps.len, current_turn_messages.len });
}

fn streamSucceeded(result: runtime_gateway_step.StreamResult) bool {
    return std.meta.activeTag(result) == .completed;
}

test "recovery checkpoints do not accumulate temporary history copies in the turn arena" {
    const support = @import("tests/support.zig");
    const Sink = struct {
        checkpoint: ?session_codec.RecoveryCheckpoint = null,
        fail: bool = false,

        fn set(raw: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail) return error.CheckpointWriteFailed;
            const next = try checkpoint.dupe(std.testing.allocator);
            if (self.checkpoint) |*old| old.deinit(std.testing.allocator);
            self.checkpoint = next;
        }

        fn clear(_: *anyopaque) !void {}
    };
    var sink: Sink = .{};
    defer if (sink.checkpoint) |*checkpoint| checkpoint.deinit(std.testing.allocator);
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    deps.ctx = &sink;
    deps.recovery_checkpoint = .{ .set = Sink.set, .clear = Sink.clear };
    var fixture: support.PromptFixture = .{};
    var finalization = TurnFinalizationGuard.init(&deps, 1, support.testLifecycleContext(
        hooks.RuntimeView.empty(),
        std.testing.allocator,
        fixture.workspace_root,
    ));
    defer finalization.deinit();
    var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer turn.deinit();
    const alloc = turn.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    // Two publications cover initial creation and replacement. Snapshot the
    // arena cursor too: capacity alone misses copies that fit in spare space.
    // Rebuilding and duplicating all prefixes of 1000 steps was quadratic.
    const checkpoint_count = 2;
    for (0..checkpoint_count) |step_index| {
        const id = try std.fmt.allocPrint(alloc, "read_{d}", .{step_index});
        const calls = try alloc.alloc(ToolCall, 1);
        calls[0] = .{ .id = id, .name = "read_file", .arguments_json = "{\"path\":\"evidence.txt\"}" };
        try messages.appendSlice(alloc, &.{
            .{ .role = .assistant, .tool_calls = calls },
            .{ .role = .tool, .tool_call_id = id, .tool_name = "read_file", .tool_result_status = .success, .content = "current evidence" ** 16 },
        });
        const retained_bytes = turn.queryCapacity();
        const retained_cursor = turn.state.used_list.?.end_index;
        try persistRecoveryCheckpoint(&deps, &finalization, fixture.job(), messages.items, "partial", "model", false, false, 10, 1, false, .transport_interrupted, .retry_request, .confirmed, .{});
        try std.testing.expectEqual(retained_bytes, turn.queryCapacity());
        try std.testing.expectEqual(retained_cursor, turn.state.used_list.?.end_index);
        try std.testing.expectEqual(step_index + 1, sink.checkpoint.?.execution.tool_steps.len);
        try std.testing.expectEqualStrings(id, sink.checkpoint.?.execution.tool_steps[step_index].tool_calls[0].id);
        try std.testing.expectEqualStrings("read_0", sink.checkpoint.?.execution.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings("current evidence" ** 16, sink.checkpoint.?.execution.tool_steps[0].tool_results[0].output);
    }
    sink.fail = true;
    const retained_bytes = turn.queryCapacity();
    const retained_cursor = turn.state.used_list.?.end_index;
    try std.testing.expectError(error.CheckpointWriteFailed, persistRecoveryCheckpoint(&deps, &finalization, fixture.job(), messages.items, "cancelled", "model", false, false, 10, 1, false, .transport_interrupted, .pause, .confirmed, .{}));
    try std.testing.expectEqual(retained_bytes, turn.queryCapacity());
    try std.testing.expectEqual(retained_cursor, turn.state.used_list.?.end_index);
    try std.testing.expectEqual(@as(usize, checkpoint_count), sink.checkpoint.?.execution.tool_steps.len);
}

/// Builds the owned full-only network record: a `provider  model  latency`
/// summary line, then aligned outcome rows rendered per connection locale.
/// Only enum labels and provider-assigned ids enter the record, never
/// provider-controlled detail text.
fn networkRecordBody(
    alloc: Allocator,
    provider: []const u8,
    model: []const u8,
    elapsed_ms: u64,
    result: *const runtime_gateway_step.StreamResult,
) !localized_text.LocalizedText {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: std.ArrayList(localized_text.Row) = .empty;
    switch (result.*) {
        .completed => |*completed| {
            if (completed.completion.finish_reason) |reason| {
                try rows.append(arena, .{ .label = localized_text.text(.output, "row_finish"), .value = .{ .literal = @tagName(reason) } });
            }
            if (completed.completion.generation_id) |generation_id| {
                try rows.append(arena, .{ .label = localized_text.text(.output, "row_generation"), .value = .{ .literal = generation_id } });
            }
            if (completed.completion.resolved_provider) |resolved| {
                try rows.append(arena, .{ .label = localized_text.text(.output, "row_served_by"), .value = .{ .literal = resolved } });
            }
            // Reported values render exactly, including zero; absent fields are omitted.
            const usage = completed.completion.usage;
            const fields = .{
                .{ "tokens_in", usage.input_tokens },
                .{ "tokens_out", usage.output_tokens },
                .{ "tokens_cache_read", usage.cache_read_tokens },
                .{ "tokens_cache_write", usage.cache_write_tokens },
                .{ "tokens_reasoning", usage.reasoning_tokens },
            };
            var tokens: std.ArrayList(localized_text.LocalizedText) = .empty;
            inline for (fields) |field| {
                if (field[1]) |count| {
                    if (tokens.items.len != 0) try tokens.append(arena, .{ .literal = "  " });
                    try tokens.append(arena, try localized_text.formatTuple(arena, .output, field[0], .{count}));
                }
            }
            if (tokens.items.len != 0) {
                try rows.append(arena, .{ .label = localized_text.text(.output, "row_tokens"), .value = .{ .concat = tokens.items } });
            }
        },
        .failed => |*failure| {
            const value: localized_text.LocalizedText = if (failure.retry_after_seconds) |seconds| .{ .concat = try arena.dupe(localized_text.LocalizedText, &.{
                .{ .literal = @tagName(failure.kind) },
                try localized_text.formatTuple(arena, .output, "network_retry_after", .{seconds}),
            }) } else .{ .literal = @tagName(failure.kind) };
            try rows.append(arena, .{ .label = localized_text.text(.output, "row_failed"), .value = value });
        },
    }
    const header = try std.fmt.allocPrint(arena, "{s}  {s}  ", .{ provider, model });
    const parts = [_]localized_text.LocalizedText{
        .{ .literal = header },
        try localized_text.formatTuple(arena, .output, "network_latency", .{elapsed_ms}),
        .{ .literal = "\n" },
        .{ .rows = rows.items },
    };
    return (localized_text.LocalizedText{ .concat = &parts }).clone(alloc);
}

/// Publishes one full-detail record per settled provider request so the
/// ctrl+o full transcript carries network call outcomes that the footer only
/// shows transiently. Publication failure never fails the turn.
fn pushNetworkRecord(
    deps: *const AgentRuntimeDeps,
    provider: model_provider.ProviderId,
    model: []const u8,
    started_ms: i64,
    result: *const runtime_gateway_step.StreamResult,
) void {
    const created_at_ms = io_mod.milliTimestamp();
    const elapsed_ms: u64 = @intCast(@max(created_at_ms - started_ms, 0));
    const body = networkRecordBody(std.heap.c_allocator, provider.label(), model, elapsed_ms, result) catch |err| {
        otel.log(.err, "agent", .{}, "network record format failed err={s}", .{@errorName(err)});
        return;
    };
    const topic = mem_utils.dupe(std.heap.c_allocator, "network") catch |err| {
        body.deinit(std.heap.c_allocator);
        otel.log(.err, "agent", .{}, "network record allocation failed err={s}", .{@errorName(err)});
        return;
    };
    const owned: types.SemanticNotice = .{
        .topic = topic,
        .tone = if (streamSucceeded(result.*)) .neutral else .warning,
        .body = body,
        .visibility = .full_only,
    };
    deps.push_event(deps.ctx, .{ .full_detail_record = .{ .notice = owned, .created_at_ms = created_at_ms } }) catch |err| {
        types.freeSemanticNotice(std.heap.c_allocator, owned);
        otel.log(.err, "agent", .{}, "network record publication failed err={s}", .{@errorName(err)});
    };
}

fn streamFailure(result: runtime_gateway_step.StreamResult) ?agent_stream_provider.Failure {
    return switch (result) {
        .completed => null,
        .failed => |failure| failure,
    };
}

fn streamCompletion(result: runtime_gateway_step.StreamResult) types.ModelCompletion {
    return switch (result) {
        .completed => |completed| completed.completion,
        .failed => .{},
    };
}

fn streamCompletionPtr(result: *runtime_gateway_step.StreamResult) ?*types.ModelCompletion {
    return switch (result.*) {
        .completed => |*completed| &completed.completion,
        .failed => null,
    };
}

fn retainCompletedResultInTurnArena(result: *runtime_gateway_step.StreamResult) void {
    switch (result.*) {
        .completed => |*completed| completed.ownership = .borrowed,
        .failed => {},
    }
}

fn projectEmptyHistoryReplay(
    arena: Allocator,
    provider: agent_stream_provider.Provider,
    selection: model_provider.ProviderSelection,
    messages: []ChatMessage,
) !void {
    for (messages, 0..) |*message, index| {
        if (message.role != .assistant) continue;
        if (message.content) |content| if (content.len != 0) continue;
        const replay = message.provider_replay orelse continue;
        if (!replay.matches(selection)) continue;
        const selected = try provider.projectReplay(arena, replay, message.tool_calls, false, true);
        if (selected) |value| if (value.parts_json.ptr == replay.parts_json.ptr) continue;
        otel.log(.debug, "history", .{}, "empty_assistant_replay_projected message_index={d} prior_bytes={d} retained_bytes={d}", .{
            index, replay.parts_json.len, if (selected) |value| value.parts_json.len else 0,
        });
        message.provider_replay = selected;
    }
}

fn isRetryableModelFailure(kind: agent_stream_provider.FailureKind) bool {
    return switch (kind) {
        .rate_limited, .server_error, .bad_gateway, .unavailable, .gateway_timeout => true,
        else => false,
    };
}

fn failureHttpStatus(kind: agent_stream_provider.FailureKind) std.http.Status {
    return switch (kind) {
        .invalid_request => .bad_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .request_too_large => .payload_too_large,
        .rate_limited => .too_many_requests,
        .server_error => .internal_server_error,
        .bad_gateway => .bad_gateway,
        .unavailable => .service_unavailable,
        .gateway_timeout => .gateway_timeout,
        .provider_error => .bad_gateway,
    };
}

fn failureStatus(failure: agent_stream_provider.Failure) std.http.Status {
    return failure.http_status orelse failureHttpStatus(failure.kind);
}

/// A reverse proxy or gateway in front of the provider (Cloudflare's 100 s
/// origin cutoff, a gateway's own upstream deadline) can give up on a long
/// thinking request before the model's first byte. Past this wait, a
/// pre-response 5xx or connection close is that cutoff, not a provider fault.
const gateway_cutoff_min_wait_ms: i64 = 30_000;

const PreResponseFailure = union(enum) {
    http: agent_stream_provider.Failure,
    network: agent_stream_provider.NetworkFailureEvidence,
};

/// Seconds the request waited before a gateway closed it with no model
/// output, or null when the failure is not a gateway cutoff. Retrying such a
/// failure can succeed (the next attempt may answer sooner), so it retries
/// under the attempt budget instead of the stall detector.
fn gatewayCutoffSeconds(
    failure: PreResponseFailure,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
    wait_started_ms: i64,
    now_ms: i64,
) ?u64 {
    if (stream_ctx.first_model_output_at_ms != null or
        stream_ctx.streamed_output_bytes != 0 or
        stream_ctx.saw_tool_start) return null;
    const waited_ms = @max(now_ms - wait_started_ms, 0);
    const long_wait = waited_ms >= gateway_cutoff_min_wait_ms;
    const cutoff = switch (failure) {
        .http => |value| switch (value.kind) {
            .server_error, .bad_gateway, .unavailable, .gateway_timeout => long_wait or
                // Cloudflare's origin timeout and a Go gateway's cancelled
                // upstream context name the cutoff even after a short wait.
                (if (value.http_status) |status| @intFromEnum(status) == 524 else false) or
                std.ascii.findIgnoreCase(value.detail orelse "", "context canceled") != null,
            else => false,
        },
        .network => |evidence| long_wait and
            evidence.cause == .transport_interrupted and
            evidence.delivery == .possibly_sent,
    };
    return if (cutoff) @intCast(@divTrunc(waited_ms, std.time.ms_per_s)) else null;
}

test "gateway cutoff needs a pre-response 5xx or close after a long wait" {
    var ctx: runtime_assistant_stream.StreamChunkContext = undefined;
    ctx.first_model_output_at_ms = null;
    ctx.streamed_output_bytes = 0;
    ctx.saw_tool_start = false;
    const canceled: PreResponseFailure = .{ .http = .{ .kind = .server_error, .detail = @constCast("{\"error\":{\"message\":\"failed to stream request: context canceled\"}}") } };
    try std.testing.expectEqual(@as(?u64, 2), gatewayCutoffSeconds(canceled, &ctx, 0, 2_400));
    const quick_500: PreResponseFailure = .{ .http = .{ .kind = .server_error } };
    try std.testing.expectEqual(@as(?u64, null), gatewayCutoffSeconds(quick_500, &ctx, 0, 2_400));
    try std.testing.expectEqual(@as(?u64, 125), gatewayCutoffSeconds(quick_500, &ctx, 0, 125_552));
    const cf_524: PreResponseFailure = .{ .http = .{ .kind = .server_error, .http_status = @enumFromInt(524) } };
    try std.testing.expectEqual(@as(?u64, 1), gatewayCutoffSeconds(cf_524, &ctx, 0, 1_000));
    const rejected: PreResponseFailure = .{ .http = .{ .kind = .invalid_request, .detail = @constCast("context canceled") } };
    try std.testing.expectEqual(@as(?u64, null), gatewayCutoffSeconds(rejected, &ctx, 0, 125_000));
    const closed: PreResponseFailure = .{ .network = .{ .cause = .transport_interrupted, .delivery = .possibly_sent } };
    try std.testing.expectEqual(@as(?u64, 100), gatewayCutoffSeconds(closed, &ctx, 0, 100_000));
    try std.testing.expectEqual(@as(?u64, null), gatewayCutoffSeconds(closed, &ctx, 0, 5_000));
    const unsent: PreResponseFailure = .{ .network = .{ .cause = .transport_interrupted, .delivery = .definitely_unsent } };
    try std.testing.expectEqual(@as(?u64, null), gatewayCutoffSeconds(unsent, &ctx, 0, 100_000));
    ctx.first_model_output_at_ms = 50_000;
    try std.testing.expectEqual(@as(?u64, null), gatewayCutoffSeconds(quick_500, &ctx, 0, 125_000));
}

fn isContextOverflowFailure(failure: agent_stream_provider.Failure) bool {
    if (failure.kind == .request_too_large) return true;
    if (failure.kind != .invalid_request) return false;
    const detail = failure.detail orelse return false;
    inline for (.{
        "context_length_exceeded",
        "exceeds the context window",
        "exceeded the context window",
        "maximum context length",
        "maximum prompt length",
        "input is too long",
        "too many input tokens",
    }) |needle| {
        if (text_utils.containsIgnoreCase(detail, needle)) return true;
    }
    return false;
}

const ContextOverflowRecoveryState = enum {
    ready,
    pending,
    used,
};

fn shouldRecoverContextOverflow(
    failure: agent_stream_provider.Failure,
    has_compactable_context: bool,
    replay_safe: bool,
    recovery_available: bool,
    cancelled: bool,
) bool {
    return !cancelled and
        recovery_available and
        has_compactable_context and
        replay_safe and
        isContextOverflowFailure(failure);
}

test "context overflow recovery is typed safe and bounded" {
    const context_failure = agent_stream_provider.Failure{
        .kind = .invalid_request,
        .detail = @constCast("AI_APICallError: input exceeds the context window"),
    };
    const unrelated_failure = agent_stream_provider.Failure{
        .kind = .invalid_request,
        .detail = @constCast("invalid tool schema"),
    };
    const grok_prompt_overflow = agent_stream_provider.Failure{
        .kind = .invalid_request,
        .detail = @constCast("This model's maximum prompt length is 1000000 but the request contains 1003383 tokens."),
    };
    const request_too_large = agent_stream_provider.Failure{
        .kind = .request_too_large,
    };
    const cases = [_]struct {
        failure: agent_stream_provider.Failure,
        has_compactable_context: bool = true,
        replay_safe: bool = true,
        recovery_available: bool = true,
        cancelled: bool = false,
        expected: bool,
    }{
        .{ .failure = context_failure, .expected = true },
        .{ .failure = grok_prompt_overflow, .expected = true },
        .{ .failure = request_too_large, .expected = true },
        .{ .failure = unrelated_failure, .expected = false },
        .{ .failure = context_failure, .has_compactable_context = false, .expected = false },
        .{ .failure = context_failure, .replay_safe = false, .expected = false },
        .{ .failure = context_failure, .recovery_available = false, .expected = false },
        .{ .failure = context_failure, .cancelled = true, .expected = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, shouldRecoverContextOverflow(
        case.failure,
        case.has_compactable_context,
        case.replay_safe,
        case.recovery_available,
        case.cancelled,
    ));
}

/// reirin never asks a model to extend an assistant message, and models without
/// prefill support reject that shape. Returns `source` unchanged, or an
/// `arena` copy ending with a host continuation when history projection left
/// the conversation on an assistant message.
fn with_replyable_conversation_tail(
    arena: Allocator,
    source: []const ChatMessage,
) Allocator.Error![]const ChatMessage {
    if (source.len == 0 or source[source.len - 1].role != .assistant) return source;
    const projected = try arena.alloc(ChatMessage, source.len + 1);
    @memcpy(projected[0..source.len], source);
    projected[source.len] = .{ .role = .user, .content = assistant_tail_continuation_prompt };
    return projected;
}

test "request tail ends with a user continuation instead of assistant prefill" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const replyable = [_]ChatMessage{
        .{ .role = .user, .content = "go" },
        .{ .role = .tool, .tool_call_id = "call", .tool_name = "read_file", .content = "result" },
    };
    try std.testing.expectEqual(@as([*]const ChatMessage, &replyable), (try with_replyable_conversation_tail(arena, &replyable)).ptr);
    try std.testing.expectEqual(@as(usize, 0), (try with_replyable_conversation_tail(arena, &.{})).len);

    const prefill = [_]ChatMessage{
        .{ .role = .user, .content = "go" },
        .{ .role = .assistant, .content = "partial answer" },
    };
    const request = try with_replyable_conversation_tail(arena, &prefill);
    try std.testing.expectEqual(prefill.len + 1, request.len);
    try std.testing.expectEqualStrings("partial answer", request[1].content.?);
    try std.testing.expectEqual(types.ChatRole.user, request[2].role);
    try std.testing.expectEqualStrings(assistant_tail_continuation_prompt, request[2].content.?);
}

/// Some provider routes reject a request that ends with tool results as an
/// assistant prefill. Returns the tail tool name when that happened.
fn postToolAssistantPrefillRejection(
    status: std.http.Status,
    detail: []const u8,
    messages: []const ChatMessage,
) ?[]const u8 {
    if (status != .bad_request or messages.len == 0) return null;
    const tail = messages[messages.len - 1];
    if (tail.role != .tool) return null;
    if (std.mem.find(u8, detail, "does not support assistant message prefill") == null or
        std.mem.find(u8, detail, "must end with a user message") == null)
    {
        return null;
    }
    return tail.tool_name orelse "unknown";
}

test "assistant prefill rejection recovers after any tool result tail" {
    const detail = "AI_APICallError: This model does not support assistant message prefill. The conversation must end with a user message.";
    const after_tool = [_]ChatMessage{
        .{ .role = .user, .content = "go" },
        .{ .role = .tool, .tool_call_id = "call", .tool_name = "subagent", .content = "failed" },
    };
    try std.testing.expectEqualStrings("subagent", postToolAssistantPrefillRejection(.bad_request, detail, &after_tool).?);
    try std.testing.expect(postToolAssistantPrefillRejection(.bad_request, "other failure", &after_tool) == null);
    try std.testing.expect(postToolAssistantPrefillRejection(.too_many_requests, detail, &after_tool) == null);
    const after_user = [_]ChatMessage{.{ .role = .user, .content = "go" }};
    try std.testing.expect(postToolAssistantPrefillRejection(.bad_request, detail, &after_user) == null);
}

fn recovery_deadline(delay_ns: u64) std.Io.Clock.Timestamp {
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    return .{
        .clock = .awake,
        .raw = started.raw.addDuration(.fromNanoseconds(@intCast(delay_ns))),
    };
}

/// `pause_flag` also ends the wait early: hosts whose cancel flag is not the
/// worker's own (the daemon's root turns) still pause without waiting out the
/// probe delay. The caller distinguishes a pause from a cancel.
fn wait_for_recovery_deadline(
    cancel_flag: *std.atomic.Value(bool),
    pause_flag: ?*std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    trace_ctx: TraceContext,
) bool {
    var recovery_span = otel.startSpan("reirin.recovery", trace_ctx, .internal);
    defer {
        recovery_span.attr("reirin.cancelled", cancel_flag.load(.seq_cst));
        recovery_span.end();
    }
    const stopped = struct {
        fn check(cancel: *std.atomic.Value(bool), pause: ?*std.atomic.Value(bool)) bool {
            return cancel.load(.seq_cst) or if (pause) |flag| flag.load(.seq_cst) else false;
        }
    }.check;
    if (comptime builtin.is_test) return !stopped(cancel_flag, pause_flag);
    std.debug.assert(deadline.clock == .awake);
    const quantum: i96 = 25 * std.time.ns_per_ms;
    while (true) {
        if (stopped(cancel_flag, pause_flag)) return false;
        const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) break;
        const remaining = now.raw.durationTo(deadline.raw).toNanoseconds();
        io_mod.getIo().sleep(.fromNanoseconds(@min(remaining, quantum)), .awake) catch |err| {
            otel.log(.warn, "agent", recovery_span.context(), "recovery wait failed err={s}", .{@errorName(err)});
            return false;
        };
    }
    return !stopped(cancel_flag, pause_flag);
}

fn recoveryPauseRequested(config: Config) bool {
    const flag = config.recovery_pause_flag orelse return false;
    return flag.load(.seq_cst);
}

fn providerFailureReplaySafe(
    completion: types.ModelCompletion,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
) bool {
    return completion.finish_reason == .provider_error and
        completionContentBytes(completion) == 0 and
        completion.tool_calls.len == 0 and
        streamReplaySafe(stream_ctx);
}

fn disableFastRouteAfterFailure(
    route_fast_mode: *bool,
    route_model: *[]const u8,
    selected_model: []const u8,
    cause: model_response_recovery.FailureCause,
    replay_safe: bool,
    trace_ctx: TraceContext,
) bool {
    if (!model_response_recovery.shouldDisableFastRoute(
        route_fast_mode.*,
        cause,
        replay_safe,
    )) return false;
    otel.event(
        .warn,
        "agent",
        "recovery_fast_fallback",
        trace_ctx,
        "failed_route={s} selected_model={s}",
        .{ route_model.*, selected_model },
    );
    route_fast_mode.* = false;
    route_model.* = selected_model;
    return true;
}

fn isTerminalProviderExecutedCompletion(completion: types.ModelCompletion) bool {
    if (completion.finish_reason != .stop) return false;
    const content = completion.content orelse return false;
    return content.len > 0 and types.allToolCallsProviderExecuted(completion.tool_calls);
}

noinline fn pushRouteRecoveryStatus(
    deps: *const AgentRuntimeDeps,
    status: types.RouteRecoveryStatus,
) !void {
    try deps.push_route_recovery_status(deps.ctx, status);
}

noinline fn clearAutoRetryStatusIfNeeded(
    deps: *const AgentRuntimeDeps,
    recovery_active: bool,
) !void {
    if (!recovery_active) return;
    try deps.push_event(deps.ctx, .clear_route_recovery_status);
}

noinline fn clear_deferred_retry_status(deps: *const AgentRuntimeDeps) void {
    clearAutoRetryStatusIfNeeded(deps, true) catch |clear_err| {
        otel.log(
            .err,
            "agent",
            .{},
            "failed to clear due retry status err={s}",
            .{@errorName(clear_err)},
        );
    };
}

noinline fn settle_deferred_tool_starts(
    deps: *const AgentRuntimeDeps,
    stream_ctx: *runtime_assistant_stream.StreamChunkContext,
    arena: Allocator,
    turn_id: u64,
    cancel_flag: *const std.atomic.Value(bool),
) void {
    const settlement = if (cancel_flag.load(.seq_cst))
        stream_ctx.provisional_statuses.finishTrackedCancelled(
            deps,
            stream_ctx.alloc,
            arena,
            turn_id,
        )
    else
        stream_ctx.provisional_statuses.finishUnmatchedRecoveryStarts(
            deps,
            stream_ctx.alloc,
            arena,
            turn_id,
            &.{},
        );
    settlement catch |err| {
        otel.log(
            .err,
            "agent",
            .{},
            "failed to settle interrupted tool starts err={s}",
            .{@errorName(err)},
        );
    };
}

test "deferred tool cleanup preserves interruption and cancellation outcomes" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    const deps = fake.deps();
    var stream_ctx = runtime_assistant_stream.StreamChunkContext{ .hooks = &deps, .turn_id = 71, .alloc = alloc };
    defer stream_ctx.deinit();
    try stream_ctx.provisional_statuses.publish(&deps, alloc, 71, "local", "read_file", .read, "Reading", "fixture.txt", null);
    try stream_ctx.provisional_statuses.publish(&deps, alloc, 71, "remote", "exa_search", .read, "Searching", null, null);
    var cancelled = std.atomic.Value(bool).init(false);
    settle_deferred_tool_starts(&deps, &stream_ctx, arena_state.allocator(), 71, &cancelled);
    try std.testing.expect(stream_ctx.provisional_statuses.visibleId(.{ .id = "local", .name = "read_file", .arguments_json = "{}" }) == null);
    try std.testing.expect(stream_ctx.provisional_statuses.visibleId(.{ .id = "remote", .name = "exa_search", .arguments_json = "{}" }) != null);
    cancelled.store(true, .seq_cst);
    settle_deferred_tool_starts(&deps, &stream_ctx, arena_state.allocator(), 71, &cancelled);
    var local_count: usize = 0;
    var remote_count: usize = 0;
    for (fake.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        if (std.mem.eql(u8, event.terminal.id.call_id, "local")) {
            try std.testing.expectEqual(.failed, event.terminal.outcome.kind);
            local_count += 1;
        } else if (std.mem.eql(u8, event.terminal.id.call_id, "remote")) {
            try std.testing.expectEqual(.cancelled, event.terminal.outcome.kind);
            remote_count += 1;
        } else return error.UnexpectedTerminalIdentity;
    }
    try std.testing.expectEqual(@as(usize, 1), local_count);
    try std.testing.expectEqual(@as(usize, 1), remote_count);
}

test "deferred tool cleanup contains publication failure and preserves tracking" {
    const support = @import("tests/support.zig");
    const Sink = struct {
        calls: usize = 0,
        failed_terminal: bool = false,

        fn push(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.failed_terminal = event == .terminal and event.terminal.outcome.kind == .failed;
            return error.TestCleanupSinkFailed;
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var deps = fake.deps();
    var sink = Sink{};
    var stream_ctx = runtime_assistant_stream.StreamChunkContext{ .hooks = &deps, .turn_id = 73, .alloc = alloc };
    defer stream_ctx.deinit();
    try stream_ctx.provisional_statuses.publish(&deps, alloc, 73, "local", "read_file", .read, "Reading", "fixture.txt", null);
    deps.ctx = &sink;
    deps.push_tool_lifecycle = Sink.push;
    var cancelled = std.atomic.Value(bool).init(false);
    settle_deferred_tool_starts(&deps, &stream_ctx, arena_state.allocator(), 73, &cancelled);
    try std.testing.expectEqual(@as(usize, 1), sink.calls);
    try std.testing.expect(sink.failed_terminal);
    try std.testing.expectEqual(@as(usize, 0), stream_ctx.provisional_statuses.terminal_ids.items.len);
    try std.testing.expect(stream_ctx.provisional_statuses.visibleId(.{ .id = "local", .name = "read_file", .arguments_json = "{}" }) != null);
}

fn pushTerminalAutoRetryStatusIfNeeded(
    deps: *const AgentRuntimeDeps,
    recovery_active: bool,
    semantic_attempt: usize,
    semantic_limit: usize,
    diagnostic: types.ModelFailureDiagnostic,
) !void {
    if (!recovery_active) return;
    try pushRouteRecoveryStatus(deps, .{
        .kind = .terminal_provider_error,
        .failed_attempt = semantic_attempt + 1,
        .attempt_limit = semantic_limit,
        .diagnostic = diagnostic,
    });
}

fn onRequiredLookStreamToolStart(
    ctx: *anyopaque,
    tool_id: []const u8,
    tool_name: []const u8,
    label_value: ?[]const u8,
    arguments_json: ?[]const u8,
) !void {
    if (!std.mem.eql(u8, tool_name, "look")) {
        runtime_assistant_stream.recordStreamToolStart(ctx, tool_name);
        return;
    }
    try runtime_assistant_stream.onStreamToolStart(
        ctx,
        tool_id,
        tool_name,
        label_value,
        arguments_json,
    );
}

const ProviderEventContext = struct {
    stream: *runtime_assistant_stream.StreamChunkContext,
    required_look: bool,
};

fn onProviderEvent(raw: *anyopaque, event: agent_stream_provider.Event) !void {
    try onProviderEventReleased(raw, event);
}

fn onProviderEventReleased(raw: *anyopaque, event: agent_stream_provider.Event) !void {
    const ctx: *ProviderEventContext = @ptrCast(@alignCast(raw));
    if (event == .tool_started) {
        if (ctx.stream.speculation) |speculation| {
            speculation.nativeStart(event.tool_started.id, event.tool_started.name, event.tool_started.arguments_json);
        }
    }
    try switch (event) {
        .content_delta => |chunk| runtime_assistant_stream.onStreamContentChunk(ctx.stream, chunk),
        .reasoning_delta => |chunk| runtime_assistant_stream.onStreamReasoningChunk(ctx.stream, chunk),
        .tool_input_delta => |chunk| runtime_assistant_stream.onStreamToolInputChunk(ctx.stream, chunk),
        .tool_started => |tool| if (ctx.required_look)
            onRequiredLookStreamToolStart(ctx.stream, tool.id, tool.name, tool.label, tool.arguments_json)
        else
            runtime_assistant_stream.onStreamToolStart(ctx.stream, tool.id, tool.name, tool.label, tool.arguments_json),
    };
}

fn unsafeNoRetryReason(
    completion: types.ModelCompletion,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
) types.RouteRecoveryUnsafeReason {
    return if (stream_ctx.saw_tool_start or completion.tool_calls.len > 0)
        .tool_start
    else
        .assistant_output;
}

fn auto_retry_status(
    failed_attempt: usize,
    attempt_limit: usize,
    cause: model_response_recovery.FailureCause,
    strategy: model_response_recovery.Strategy,
    delay_seconds: u64,
    retry_deadline: ?std.Io.Clock.Timestamp,
    diagnostic: types.ModelFailureDiagnostic,
) types.RouteRecoveryStatus {
    return .{
        .kind = .auto_retry,
        .failed_attempt = failed_attempt,
        .attempt_limit = attempt_limit,
        .cause = switch (cause) {
            .transport_interrupted => .network_interrupted,
            .connectivity_lost => .connectivity_lost,
            .response_interrupted => .response_interrupted,
            .provider_stream_timeout => .provider_stream_timeout,
            .provider_unavailable => .provider_unavailable,
            .gateway_cutoff => .gateway_cutoff,
            .rate_limited => .rate_limited,
            .system_resumed => .system_resumed,
            .compaction_prepared => .compaction_prepared,
            .authentication => .authentication,
            .request_limit_reached => .request_limit_reached,
            .content_filter => null,
        },
        .action = switch (strategy) {
            .retry_request => .retrying_request,
            .continue_response => .continuing_response,
            .regenerate_tool => .regenerating_tool,
            .continue_after_confirmed_tool => .continuing_after_tool,
            .reconcile_tool => .reconciling_tool,
            .wait_for_connectivity => .waiting_for_connectivity,
            .probe_liveness => .checking_liveness,
            .pause => .paused,
            .stop => null,
        },
        .delay_seconds = delay_seconds,
        .retry_deadline = retry_deadline,
        .diagnostic = diagnostic,
    };
}

/// The status row must not change shape between the wait and the in-flight
/// beat: when the countdown segment vanished, right-aligned footer content
/// shifted with it. Mirror exactly what the wait row displayed (the segment
/// appears only when the wait rendered one); the next failure or the
/// recovered status replaces it.
fn inFlightDelaySeconds(delay_ns: u64) u64 {
    return delay_ns / std.time.ns_per_s;
}

fn pushAutoRetryStatus(
    deps: *const AgentRuntimeDeps,
    failed_attempt: usize,
    attempt_limit: usize,
    cause: model_response_recovery.FailureCause,
    decision: model_response_recovery.Decision,
    diagnostic: types.ModelFailureDiagnostic,
) !std.Io.Clock.Timestamp {
    const deadline = recovery_deadline(decision.delay_ns);
    try pushRouteRecoveryStatus(deps, auto_retry_status(
        failed_attempt,
        attempt_limit,
        cause,
        decision.strategy,
        decision.delay_ns / std.time.ns_per_s,
        deadline,
        diagnostic,
    ));
    return deadline;
}

const ProviderAdmission = struct {
    deps: *const AgentRuntimeDeps,
    stream: *runtime_assistant_stream.StreamChunkContext,
    pending_status: *?types.RouteRecoveryStatus,

    fn admit(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try runtime_assistant_stream.publishTurnPhase(self.stream, .thinking);
        if (self.pending_status.*) |status| {
            try pushRouteRecoveryStatus(self.deps, status);
            self.pending_status.* = null;
        }
    }
};

fn pushAutoRecoveredStatus(
    deps: *const AgentRuntimeDeps,
    retry_count: usize,
    attempt_limit: usize,
) !void {
    try pushRouteRecoveryStatus(deps, .{
        .kind = .auto_recovered,
        .succeeded_attempt = retry_count + 1,
        .attempt_limit = attempt_limit,
    });
}

fn pushTerminalProviderFailureStatus(
    deps: *const AgentRuntimeDeps,
    attempts: usize,
    attempt_limit: usize,
    completion: types.ModelCompletion,
    diagnostic: types.ModelFailureDiagnostic,
) !void {
    const reason = completion.finish_reason orelse return;
    if (reason == .content_filter) {
        try pushRouteRecoveryStatus(deps, .{
            .kind = .content_filter,
            .required_action = .change_request,
            .diagnostic = diagnostic,
        });
        return;
    }
    try pushRouteRecoveryStatus(deps, .{
        .kind = .terminal_provider_error,
        .failed_attempt = attempts,
        .attempt_limit = attempt_limit,
        .diagnostic = diagnostic,
    });
}

fn finishRecoveryPaused(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    stream_ctx: *runtime_assistant_stream.StreamChunkContext,
    arena: Allocator,
    finish_trace: *PromptFinishTrace,
    cause: model_response_recovery.FailureCause,
    consumed_attempts: usize,
    attempt_limit: usize,
    required_action: types.ModelRecoveryRequiredAction,
    diagnostic: ?types.ModelFailureDiagnostic,
) !void {
    try stream_ctx.finish_code_action(.failed);
    try stream_ctx.provisional_statuses.finishUnmatchedRecoveryStarts(
        deps,
        stream_ctx.alloc,
        arena,
        finalization.turn_id,
        &.{},
    );
    try pushRouteRecoveryStatus(deps, .{
        .kind = .terminal_provider_error,
        .failed_attempt = consumed_attempts,
        .attempt_limit = attempt_limit,
        .cause = checkpointCause(cause),
        .action = .paused,
        .required_action = required_action,
        .diagnostic = diagnostic orelse defaultRecoveryDiagnostic(cause),
    });
    try finalization.finish(.paused, null, null);
    finish_trace.finish("recovery_paused");
}

/// No-progress stop: the exchange kept failing at the same point, so the turn
/// ends honestly (terminal, prompt restored) instead of pausing or restarting
/// forever. Used when decide() returns stop + surface_stall.
fn finishRecoveryStalled(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    stream_ctx: *runtime_assistant_stream.StreamChunkContext,
    arena: Allocator,
    finish_trace: *PromptFinishTrace,
    cause: model_response_recovery.FailureCause,
    consumed_attempts: usize,
    attempt_limit: usize,
    diagnostic: ?types.ModelFailureDiagnostic,
) !void {
    try stream_ctx.finish_code_action(.failed);
    try stream_ctx.provisional_statuses.finishUnmatchedRecoveryStarts(
        deps,
        stream_ctx.alloc,
        arena,
        finalization.turn_id,
        &.{},
    );
    try pushRouteRecoveryStatus(deps, .{
        .kind = .terminal_provider_error,
        .failed_attempt = consumed_attempts,
        .attempt_limit = attempt_limit,
        .cause = checkpointCause(cause),
        .required_action = .surface_stall,
        .diagnostic = diagnostic orelse defaultRecoveryDiagnostic(cause),
    });
    // A stall-stopped turn is terminally dead: without clearing the durable
    // checkpoint, the next resume would auto-continue it and re-spend attempts
    // on a turn the UI already called stopped.
    if (deps.recovery_checkpoint) |effect| {
        effect.clear(deps.ctx) catch |err| {
            otel.log(.err, "agent", .{}, "recovery checkpoint clear on stall stop failed err={s}", .{@errorName(err)});
        };
    }
    try finalization.finish(.failed, null, null);
    finish_trace.finish("recovery_stalled");
}

fn pushUnsafeNoRetryStatus(
    deps: *const AgentRuntimeDeps,
    reason: types.RouteRecoveryUnsafeReason,
    diagnostic: types.ModelFailureDiagnostic,
) !void {
    try pushRouteRecoveryStatus(deps, .{
        .kind = switch (reason) {
            .assistant_output => .unsafe_assistant_output,
            .tool_start => .unsafe_tool_start,
        },
        .diagnostic = diagnostic,
    });
}

// Elapsed recovery time from a wall-clock anchor. Wall-clock deltas can go
// negative under NTP correction; a backward step reads as zero elapsed,
// never a trap.
fn recoveryElapsedNs(recovery_started_at_ms: ?i64) ?u64 {
    const started = recovery_started_at_ms orelse return null;
    const delta_ms = io_mod.milliTimestamp() - started;
    if (delta_ms <= 0) return 0;
    return @as(u64, @intCast(delta_ms)) * std.time.ns_per_ms;
}

/// A turn that can never recover hands the user's prompt back to the composer
/// so nothing typed is lost. Only genuine user turns restore: resumed recovery
/// jobs and subagent turns keep their own state. A corrected prompt restores
/// the text the user typed, not the correction.
fn restorePromptAfterTerminalFailure(
    deps: *const AgentRuntimeDeps,
    job: QueuedPrompt,
    config: Config,
) void {
    if (config.origin != .root) return;
    if (job.recovery_checkpoint != null) return;
    const restore = deps.restore_failed_prompt orelse return;
    const typed = if (job.correction) |correction| correction.original else job.prompt;
    const prompt = std.mem.trim(u8, typed, " \t\r\n");
    if (prompt.len == 0) return;
    restore(deps.ctx, prompt) catch |err| {
        otel.log(.err, "agent", .{}, "failed to restore terminal-failure prompt err={s}", .{@errorName(err)});
    };
}

// A user-cancelled turn's durable checkpoint dies with it; otherwise the next
// resume would auto-continue a turn the user explicitly stopped. Covers the
// model-response cancel paths, including a cancel during an episode's first
// retry wait; no-ops when no checkpoint exists.
fn clearRecoveryCheckpointOnUserCancel(deps: *const AgentRuntimeDeps) void {
    const effect = deps.recovery_checkpoint orelse return;
    effect.clear(deps.ctx) catch |err| {
        otel.log(.err, "agent", .{}, "recovery checkpoint clear on cancel failed err={s}", .{@errorName(err)});
    };
}

fn defaultRecoveryDiagnostic(cause: model_response_recovery.FailureCause) types.ModelFailureDiagnostic {
    if (cause == .content_filter) return types.ModelFailureDiagnostic.init("content_filter");
    return types.ModelFailureDiagnostic.forCause(checkpointCause(cause));
}

fn defaultRecoveryDiagnosticText(cause: model_response_recovery.FailureCause) []const u8 {
    if (cause == .content_filter) return "content_filter";
    return types.ModelFailureDiagnostic.defaultTextForCause(checkpointCause(cause));
}

fn prepareExternalFailureDiagnostic(
    alloc: Allocator,
    raw: []const u8,
    fallback: []const u8,
) !types.ModelFailureDiagnostic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const owned_source = if (trimmed.len > 0 and !hasDiagnosticIdentifier(trimmed))
        try std.fmt.allocPrint(alloc, "{s}: {s}", .{ fallback, trimmed })
    else
        null;
    defer if (owned_source) |source| mem_utils.free(alloc, source);
    const source = owned_source orelse if (trimmed.len > 0) trimmed else fallback;
    const masked = try text_utils.maskSecrets(alloc, source);
    defer if (masked.ptr != source.ptr) mem_utils.free(alloc, masked);

    var encoded = try text_utils.encodeTerminalSafe(
        alloc,
        masked,
        types.ModelFailureDiagnostic.max_bytes,
    );
    defer encoded.deinit(alloc);
    if (encoded.bytes.len == 0) return types.ModelFailureDiagnostic.init(fallback);
    return types.ModelFailureDiagnostic.init(encoded.bytes);
}

fn hasDiagnosticIdentifier(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, ": ")) |separator| {
        if (separator == 0) return false;
        return std.mem.indexOfAny(u8, text[0..separator], " \t\r\n") == null;
    }
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return false;
    }
    return text.len > 0;
}

fn providerCompletionDiagnostic(
    alloc: Allocator,
    completion: types.ModelCompletion,
    fallback: []const u8,
) !types.ModelFailureDiagnostic {
    return prepareExternalFailureDiagnostic(
        alloc,
        completion.provider_failure_detail orelse "",
        fallback,
    );
}

fn httpFailureDiagnostic(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
) !types.ModelFailureDiagnostic {
    const formatted = try gateway_error_format.formatHttpRecoveryDiagnostic(alloc, status, detail);
    defer mem_utils.free(alloc, formatted);
    return types.ModelFailureDiagnostic.init(formatted);
}

fn gatewayCutoffDiagnostic(waited_seconds: u64) types.ModelFailureDiagnostic {
    var buf: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    return types.ModelFailureDiagnostic.init(std.fmt.bufPrint(
        &buf,
        "gateway closed the request after {d}s before the model responded",
        .{waited_seconds},
    ) catch unreachable);
}

fn traceRouteFailure(
    step_ctx: TraceContext,
    selected_model: []const u8,
    route_model: []const u8,
    fast_mode: bool,
    semantic_attempt: usize,
    semantic_limit: usize,
    completion: types.ModelCompletion,
    stream_ctx: *const runtime_assistant_stream.StreamChunkContext,
    retry: bool,
) void {
    const reason = if (completion.finish_reason) |value|
        value.label()
    else if (completion.provider_failure_cause == .gateway_stream_timeout)
        "error"
    else
        return;
    otel.event(
        .warn,
        "agent",
        "route_failure",
        step_ctx,
        "selected_model={s} route={s} fast_mode={s} semantic_attempt={d}/{d} finish_reason={s} saw_content={s} saw_tool_start={s} retry={s} detail_bytes={d}",
        .{
            selected_model,
            route_model,
            if (fast_mode) "true" else "false",
            semantic_attempt,
            semantic_limit,
            reason,
            if (stream_ctx.saw_visible_text or completionContentBytes(completion) > 0) "true" else "false",
            if (stream_ctx.saw_tool_start) "true" else "false",
            if (retry) "true" else "false",
            if (completion.provider_failure_detail) |detail| detail.len else 0,
        },
    );
}

const RootRequestCapture = struct {
    allocator: Allocator,
    snapshot: ?review_scope.Snapshot = null,
};

/// Uses the ordinary root preparation path, stopping at RequestData before
/// serialization, compaction, provider admission, or execution. Agent owns the
/// public idle-capture API and supplies isolated conversation state here.
pub fn captureRootRequest(
    agent: *runtime_agent.Agent,
    backing: Allocator,
    provided_deps: *const AgentRuntimeDeps,
    lifecycle: LifecycleContext,
    config: Config,
    job: QueuedPrompt,
) anyerror!review_scope.Snapshot {
    if (config.origin != .root or lifecycle.scope.kind == .subagent) return error.NotRootRequest;
    var deps = provided_deps.*;
    // Capturing is not a host turn: do not consume steering or publish notices.
    // Context producers and tool snapshots remain the ordinary read-only inputs.
    deps.turn_capture = null;
    deps.take_steering_boundary = null;
    deps.push_text = CapturePresentation.text;
    deps.push_system_notice = CapturePresentation.notice;
    deps.push_context_notice = CapturePresentation.notice;
    deps.push_skill_discovery_notice = CapturePresentation.discovery;
    deps.push_skill_load_notice = CapturePresentation.skill_load;
    deps.push_interactive_notice = CapturePresentation.interactive;
    var capture_config = config;
    capture_config.telemetry_steps = null;
    capture_config.recovery_pause_flag = null;
    var capture_job = job;
    if (capture_job.turn_id == 0) capture_job.turn_id = otel.nextTurnId();
    var finalization = TurnFinalizationGuard.init(&deps, capture_job.turn_id, lifecycle);
    defer finalization.deinit();
    var capture: RootRequestCapture = .{ .allocator = backing };
    errdefer if (capture.snapshot) |*snapshot| snapshot.deinit();
    try processQueuedPromptInner(&deps, null, lifecycle, capture_config, capture_job, &finalization, agent, &capture);
    return capture.snapshot orelse error.Cancelled;
}

const CapturePresentation = struct {
    fn text(_: *anyopaque, _: runtime_deps.TextEmission) !void {}
    fn notice(_: *anyopaque, _: []const u8) !void {}
    fn discovery(_: *anyopaque, _: skill_contract.DiscoveryNotice) !void {}
    fn skill_load(_: *anyopaque, _: skill_contract.ExplicitLoadNotice) !void {}
    fn interactive(_: *anyopaque, _: types.SemanticNotice) !void {}
};

test "fresh root capture matches ordinary request without advancing the root" {
    const support = @import("tests/support.zig");
    const builtin_tools = @import("../../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "ordinary reply", .finish_reason = .stop }});
    defer gateway.deinit();
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.agent_stream_provider = gateway.provider();
    fake.static_context_text = "ordinary project context";
    fake.runtime_context_text = "ordinary runtime overlay";
    fake.turn_context_text = "ordinary current environment";
    fake.enable_recovery_checkpoint = true;
    const deps = fake.deps();
    var fixture: support.PromptFixture = .{};
    var config = fixture.config();
    config.system_prompt = "ordinary system";
    config.advertised_tool_names = &.{"shell"};
    config.advertised_functions = &.{builtin_tools.shell.model_schema};
    config.retain_review_scope = true;
    var schema_arena = std.heap.ArenaAllocator.init(alloc);
    defer schema_arena.deinit();
    const dynamic_schema = try std.json.parseFromSliceLeaky(std.json.Value, schema_arena.allocator(), "{\"type\":\"object\",\"properties\":{}}", .{});
    config.initial_dynamic_tools = &.{.{ .name = "mcp_capture", .description = "ordinary dynamic tool", .input_schema = dynamic_schema }};
    var job = fixture.job();
    job.turn_id = 42;
    job.context_snapshot = .{ .contribution = .{
        .provider_id = @constCast("test.default_context"),
        .content = @constCast("ordinary project context"),
    } };
    job.account_id = @constCast("ordinary-account");
    var lifecycle = support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, config.workspace_root);
    lifecycle.scope.session_id = "ordinary-session";
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    _ = try agent.recordHostReminder(.setting_change, "ordinary pending note", "capture-note");
    var snapshot = try agent.capture_root_request(alloc, &deps, lifecycle, config, job);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 0), gateway.index);
    try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), fake.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), fake.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_checkpoint_calls);
    try std.testing.expectEqual(@as(usize, 0), agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), agent.pending_reminders.items.len);
    try std.testing.expect(agent.fresh);
    try std.testing.expect(!agent.prefixIsPinned());
    try std.testing.expect((try agent.review_snapshot()) == null);
    try std.testing.expectEqualStrings(job.model, snapshot.data.model);
    try std.testing.expectEqualStrings("ordinary-session", snapshot.session_id.?);
    try std.testing.expectEqualStrings("ordinary-account", snapshot.credential.direct.account_id.?);
    try std.testing.expectEqualStrings("key", snapshot.credential.secret().?);
    try std.testing.expectEqual(types.ToolChoice.auto, snapshot.data.tool_choice);
    try std.testing.expectEqual(@as(usize, 1), snapshot.data.tools.selected_dynamic.len);
    try std.testing.expectEqualStrings("mcp_capture", snapshot.data.tools.selected_dynamic[0].name);
    const captured_body = (try snapshot.provider.buildRequest(alloc, snapshot.data)).?;
    defer alloc.free(captured_body);
    try processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
    try std.testing.expectEqual(@as(usize, 1), gateway.index);
    try std.testing.expectEqualStrings(captured_body, gateway.request_bodies.items[0]);
    var retained = (try agent.review_snapshot()).?;
    defer retained.deinit();
    const retained_body = (try retained.provider.buildRequest(alloc, retained.data)).?;
    defer alloc.free(retained_body);
    try std.testing.expectEqualStrings(captured_body, retained_body);
}

test "cancelled root capture preserves canonical reminders and emits no turn" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.enable_recovery_checkpoint = true;
    const deps = fake.deps();
    var fixture: support.PromptFixture = .{};
    fixture.cancel_flag.store(true, .release);
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    _ = try agent.recordHostReminder(.setting_change, "keep this note", "capture-cancel");
    try std.testing.expectError(error.Cancelled, agent.capture_root_request(alloc, &deps, support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, fixture.workspace_root), fixture.config(), fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), agent.pending_reminders.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), fake.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_checkpoint_calls);
    try std.testing.expect(agent.fresh);
    try std.testing.expect(!agent.prefixIsPinned());
}

test "root capture preserves pinned conversation after canonical state is cleared" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.agent_stream_provider = gateway.provider();
    const deps = fake.deps();
    var fixture: support.PromptFixture = .{};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("earlier root request") },
        .assistant = @constCast("earlier root answer"),
    } });
    var job = fixture.job();
    job.history = agent.history.items;
    const pinned = try agent.pinStablePrefix(alloc, job.provider.label(), job.model, &.{.{ .role = .system, .content = "previously pinned system" }});
    var snapshot = try agent.capture_root_request(alloc, &deps, support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, fixture.workspace_root), fixture.config(), job);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("previously pinned system", snapshot.data.instructions[0].content.?);
    try std.testing.expect(agent.pinned_prefix.?.messages.ptr == pinned.ptr);
    try std.testing.expect(agent.response_language == null);
    try std.testing.expectEqual(@as(usize, 1), agent.history.items.len);
    agent.clearHistory(alloc);
    try std.testing.expectEqualStrings("previously pinned system", snapshot.data.instructions[0].content.?);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const requests = try snapshot.originalRequests(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqualStrings("earlier root request", requests[0]);
    try std.testing.expectEqualStrings("user prompt", requests[1]);
    try std.testing.expectEqual(@as(usize, 0), gateway.index);
    try std.testing.expectEqual(@as(usize, 0), fake.finalization_count);
}

pub fn processAgentPrompt(
    agent: *runtime_agent.Agent,
    provided_deps: *const AgentRuntimeDeps,
    semantic_presentation: ?runtime_assistant_stream.SemanticPresentationSink,
    lifecycle: LifecycleContext,
    config: Config,
    job: QueuedPrompt,
) !void {
    var local_capture = @import("turn_capture.zig").TurnCapture.init(std.heap.c_allocator);
    defer local_capture.deinit();
    var effective_deps = provided_deps.*;
    if (effective_deps.turn_capture == null and config.orchestration) {
        effective_deps.turn_capture = &local_capture;
    }
    const deps = &effective_deps;
    if (deps.turn_capture) |capture| capture.reset();
    if (deps.compaction_failure) |out| out.* = null;
    var effective_job = job;
    if (effective_job.turn_id == 0) {
        effective_job.turn_id = otel.nextTurnId();
    }
    var effective_config = config;
    if (effective_config.origin == .subagent and effective_config.subagent_id == 0) {
        effective_config.subagent_id = otel.nextSubagentId();
    }
    var effective_lifecycle = lifecycle;
    if (effective_config.origin == .subagent and
        effective_lifecycle.scope.kind == .subagent and
        effective_lifecycle.scope.subagent_id == null)
    {
        effective_lifecycle.scope.subagent_id = effective_config.subagent_id;
    }
    agent.startTurn();
    if (deps.turn_capture) |capture| capture.started = true;
    var turn_parent = if (effective_config.origin == .subagent) effective_config.telemetry_ctx else otel.rootContext(effective_job.turn_id);
    // A subagent inherits its parent's telemetry session, so the requesting
    // session's /trace attributes the child's calls; only a parentless child
    // falls back to its own session.
    if (effective_config.origin == .root or turn_parent.session_id == null)
        turn_parent.session_id = effective_lifecycle.scope.session_id;
    turn_parent.turn_id = effective_job.turn_id;
    turn_parent.subagent_id = effective_config.subagent_id;
    var turn_span = otel.startSpan("reirin.turn", turn_parent, .internal);
    effective_config.telemetry_ctx = turn_span.context();
    effective_lifecycle.telemetry_ctx = turn_span.context();
    const turn_kind = if (effective_config.origin == .subagent) "subagent" else @tagName(effective_config.turn_kind);
    turn_span.attr("reirin.turn.kind", turn_kind);
    var turn_steps: usize = 0;
    effective_config.telemetry_steps = &turn_steps;
    if (otel.contentEnabled()) {
        var messages_json: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer messages_json.deinit();
        if (std.json.Stringify.value(.{.{ .role = "user", .content = effective_job.prompt }}, .{}, &messages_json.writer)) |_| {
            turn_span.content("gen_ai.input.messages", messages_json.written());
        } else |err| {
            otel.log(.warn, "agent", turn_span.context(), "turn input serialization failed err={s}", .{@errorName(err)});
        }
    }
    var finalization = TurnFinalizationGuard.init(
        deps,
        effective_job.turn_id,
        effective_lifecycle,
    );
    finalization.agent = agent;
    defer finalization.deinit();
    defer {
        const outcome = if (finalization.outcome) |outcome| @tagName(outcome) else "failed";
        turn_span.attr("reirin.outcome", outcome);
        turn_span.attr("reirin.steps", turn_steps);
        otel.count("reirin.turns", turn_span.context(), 1, .{ .outcome = outcome, .kind = turn_kind });
        turn_span.end();
    }

    processQueuedPromptInner(deps, semantic_presentation, effective_lifecycle, effective_config, effective_job, &finalization, agent, null) catch |err| {
        if (deps.turn_capture) |capture| capture.failed = true;
        if (finalization.state == .open) {
            finalization.finish(.failed, null, null) catch |finalization_err| {
                if (deps.compaction_failure) |out| out.* = null;
                turn_span.fail(@errorName(finalization_err));
                return finalization_err;
            };
        }
        turn_span.fail(@errorName(err));
        return err;
    };
    if (finalization.state == .open) {
        finalization.finish(.completed, null, null) catch |err| {
            turn_span.fail(@errorName(err));
            return err;
        };
    }
}

fn appendPermissionFeedbackAfterToolResult(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    batch: *runtime_tool_batch.StepBatchState,
    source_tool_call_id: []const u8,
    feedback: []const []const u8,
) !void {
    try runtime_tool_batch.appendPermissionFeedback(
        arena,
        batch,
        source_tool_call_id,
        feedback,
    );
    for (feedback) |text| {
        if (text.len == 0) continue;
        const event = worker_runtime.WorkerEvent{
            .append_user_feedback = try types.dupeUserTurn(std.heap.c_allocator, .{ .text = @constCast(text) }),
        };
        errdefer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        try deps.push_event(deps.ctx, event);
    }
}

fn requiresResolvedRequestCapabilities(
    has_images: bool,
    vision_policy_needs_capabilities: bool,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    available: model_capabilities.Capabilities,
) bool {
    return has_images or
        available.context_window == null or
        (vision_policy_needs_capabilities and available.image_input_support == .unknown) or
        (!effort.isDefault() and !model_capabilities.reasoningEffortSupported(available, effort)) or
        (fast_mode and !available.supports_fast_mode);
}

/// Output room reserved in compaction capacity math. Never serialized.
fn output_reserve_tokens(capabilities: model_capabilities.Capabilities) ?u32 {
    const max_output_tokens = capabilities.max_output_tokens orelse return null;
    const context_window = capabilities.context_window orelse return max_output_tokens;
    if (max_output_tokens >= context_window) return null;
    return max_output_tokens;
}

const PreparedSkills = struct {
    catalog: ?*const skill_runtime.BoundedPromptSection = null,
    explicit: ?*const skill_invocation.ExplicitPromptSection = null,
    banned_names: []const []const u8 = &.{},
};

fn prepareSkillCatalog(
    alloc: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    context_window: ?u32,
) !?skill_runtime.BoundedPromptSection {
    if (config.skill_catalog.skills.len == 0 and config.skill_catalog.diagnostics.len == 0) return null;
    var section = try skill_runtime.buildSkillPrompt(
        alloc,
        config.skill_catalog.skills,
        config.skill_catalog.diagnostics,
        config.context_limits,
        context_window,
    );
    errdefer section.deinit(alloc);
    if (section.notice) |notice| try deps.pushContextNotice(notice);
    if (section.diagnostic_notice) |notice| try deps.pushSkillDiscoveryNotice(.{ .canonical_text = notice, .diagnostics = config.skill_catalog.diagnostics }, config.telemetry_ctx);
    return section;
}

fn processQueuedPromptInner(
    deps: *const AgentRuntimeDeps,
    semantic_presentation: ?runtime_assistant_stream.SemanticPresentationSink,
    lifecycle: LifecycleContext,
    config: Config,
    borrowed_job: QueuedPrompt,
    finalization: *TurnFinalizationGuard,
    agent: *runtime_agent.Agent,
    capture_request: ?*RootRequestCapture,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var job = borrowed_job;
    if (job.recovery_checkpoint) |checkpoint| job.host_continuation = checkpoint.user.host_continuation;
    job.account_id = if (borrowed_job.account_id) |account_id|
        try mem_utils.dupe(arena, account_id)
    else
        null;
    // A resumed checkpoint carries the durable correction metadata for its
    // user turn, borrowed for the life of this job.
    if (job.recovery_checkpoint) |checkpoint| job.correction = checkpoint.user.correction;

    var summary_accumulator = runtime_telemetry.TurnSummaryAccumulator.init(
        io_mod.milliTimestamp(),
        if (config.origin == .root) job.prompt else "",
    );
    const turn_id = job.turn_id;
    var finish_trace = PromptFinishTrace{ .ctx = config.telemetry_ctx };
    errdefer {
        if (config.cancel_flag.load(.seq_cst)) {
            runtime_telemetry.traceCancelObserved(finish_trace.ctx, false);
            finish_trace.finish("cancelled");
        } else {
            finish_trace.finish("http_error");
        }
    }

    const base_nested_terminal_advertised = request_union_schema_advertised(config.advertised_functions, "shell");
    const base_nested_subagent_advertised = request_union_schema_advertised(config.advertised_functions, "subagent");

    var stable_prefix: std.ArrayList(ChatMessage) = .empty;
    defer stable_prefix.deinit(arena);

    var history_messages: std.ArrayList(ChatMessage) = .empty;
    defer history_messages.deinit(arena);

    var within_turn_suffix: std.ArrayList(ChatMessage) = .empty;
    defer within_turn_suffix.deinit(arena);
    if (job.recovery_checkpoint) |checkpoint| {
        try agent.restorePersistedConversationState(checkpoint.execution.conversation_pins);
        for (checkpoint.user.images) |attachment| {
            var verified = image_attachments.loadVerifiedSnapshot(
                std.heap.c_allocator,
                attachment,
                .{ .cancel_flag = config.cancel_flag },
            ) catch |err| {
                otel.log(.err, "images", config.telemetry_ctx, "recovery_snapshot_unavailable image_id={d} reason={s}", .{ attachment.id, @errorName(err) });
                return if (err == error.FileNotFound) error.MissingImageSnapshot else err;
            };
            verified.deinit(std.heap.c_allocator);
        }
        try session_runtime.appendExecutionMemoryChatMessages(
            arena,
            &within_turn_suffix,
            checkpoint.execution,
        );
        finalization.recovery_checkpoint = .{
            .suffix_len = within_turn_suffix.items.len,
            .consumed_attempts = restoredConsumedAttempts(checkpoint),
            .outstanding_reservation = false,
            .cause = restoredRecoveryCause(checkpoint.cause),
            .strategy = restoredRecoveryStrategy(checkpoint),
            .tool_evidence = restoredRecoveryToolEvidence(checkpoint.tool_state),
        };
    }

    // The overlay arena is reset for every model step so refreshed env,
    // background snapshots do not accumulate for the whole turn.
    var overlay_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(overlay_arena_state);

    var local_grants: std.ArrayList(PermissionGrant) = .empty;
    defer local_grants.deinit(arena);

    var completed_tool_names: std.ArrayList([]u8) = .empty;
    defer completed_tool_names.deinit(arena);
    var interrupted_persisted = false;

    otel.event(.info, "agent", "prompt_start", finish_trace.ctx, "prompt_bytes={d} model={s}", .{ job.prompt.len, job.model });

    const has_image_input = job.images.len > 0 or job.authorized_image_catalog.len > 0;
    const vision_fallback_available = config.provider_capabilities.vision_fallback and
        deps.tool_registry.lookup("look") != null;
    var request_capabilities = deps.available_model_capabilities(deps.ctx, job.model);
    if (requiresResolvedRequestCapabilities(
        has_image_input,
        vision_fallback_available,
        config.effort,
        config.fast_mode,
        request_capabilities,
    )) {
        request_capabilities = deps.resolve_model_capabilities(deps.ctx, arena, job.model) catch |err| {
            if (err != error.Cancelled) return err;
            if (capture_request != null) return err;
            runtime_telemetry.traceCancelObserved(finish_trace.ctx, false);
            var terminal_materializing = false;
            try runtime_interruption.persistInterruptedTurnOnce(
                deps,
                finalization,
                job,
                null,
                null,
                completed_tool_names.items,
                &interrupted_persisted,
                finish_trace.ctx,
                within_turn_suffix.items,
                null,
                &terminal_materializing,
            );
            finish_trace.finish("interrupted");
            return;
        };
    }
    if (config.cancel_flag.load(.seq_cst)) {
        if (capture_request != null) return error.Cancelled;
        runtime_telemetry.traceCancelObserved(finish_trace.ctx, false);
        var terminal_materializing = false;
        try runtime_interruption.persistInterruptedTurnOnce(
            deps,
            finalization,
            job,
            null,
            null,
            completed_tool_names.items,
            &interrupted_persisted,
            finish_trace.ctx,
            within_turn_suffix.items,
            null,
            &terminal_materializing,
        );
        finish_trace.finish("interrupted");
        return;
    }
    // Reject image input before pinning context or recording host reminders.
    // Otherwise a reminder-only suffix can commit the rejected user turn.
    if (has_image_input and visionPolicy(
        request_capabilities.image_input_support,
        config.provider_capabilities.vision_fallback,
        deps.tool_registry.lookup("look") != null,
        job.images.len > 0,
    ).route == .unavailable) {
        switch (request_capabilities.image_input_support) {
            .unknown => {
                otel.event(.warn, "model_catalog", "image_gate", config.telemetry_ctx, "model={s} image_support=unknown err=ModelImageCapabilityUnavailable", .{job.model});
                return error.ModelImageCapabilityUnavailable;
            },
            .non_native => {
                otel.event(.warn, "model_catalog", "image_gate", config.telemetry_ctx, "model={s} image_support=non_native err=SubscriptionNativeImageUnavailable", .{job.model});
                return error.SubscriptionNativeImageUnavailable;
            },
            .native => unreachable,
        }
    }
    var skill_references = if (config.skill_selection_captured) captured: {
        const selections = try arena.alloc(skill_runtime.ExplicitSelection, config.skill_ambiguities.len);
        for (selections, config.skill_ambiguities) |*selection, name| selection.* = .{ .ambiguous = name };
        break :captured skill_runtime.ExplicitSkillReferences{ .selections = selections };
    } else try skill_runtime.collectExplicitSkillReferences(arena, job.prompt, config.skill_catalog.skills);
    defer skill_references.deinit(arena);
    var skill_section = try prepareSkillCatalog(arena, deps, config, request_capabilities.context_window);
    defer if (skill_section) |*section| section.deinit(arena);
    var explicit_section: ?skill_invocation.ExplicitPromptSection = null;
    defer if (explicit_section) |*section| section.deinit(arena);
    if (skill_section != null or config.skill_bindings.len > 0 or config.skill_ambiguities.len > 0) {
        explicit_section = skill_invocation.buildExplicitPromptSection(arena, config.skill_catalog, skill_references, config.skill_bindings, config.context_limits, config.cancel_flag) catch |err| {
            if (capture_request != null) return err;
            if (err != error.Cancelled or !config.cancel_flag.load(.seq_cst)) return err;
            runtime_telemetry.traceCancelObserved(finish_trace.ctx, false);
            var terminal_materializing = false;
            try runtime_interruption.persistInterruptedTurnOnce(
                deps,
                finalization,
                job,
                null,
                null,
                completed_tool_names.items,
                &interrupted_persisted,
                finish_trace.ctx,
                within_turn_suffix.items,
                null,
                &terminal_materializing,
            );
            finish_trace.finish("interrupted");
            return;
        };
        if (explicit_section.?.notice) |notice| try deps.pushContextNotice(notice);
        if (explicit_section.?.diagnostic_notice) |notice| try deps.pushSkillDiscoveryNotice(.{ .canonical_text = notice, .diagnostics = explicit_section.?.diagnostics }, config.telemetry_ctx);
        if (explicit_section.?.humanLoadNotice()) |notice| try deps.pushSkillLoadNotice(notice);
    }
    var reconstructed_context = reconstructProjectContext(arena, deps, config, job) catch |err| {
        if (capture_request != null) return err;
        if (err != error.Cancelled or !config.cancel_flag.load(.seq_cst)) return err;
        runtime_telemetry.traceCancelObserved(finish_trace.ctx, false);
        var terminal_materializing = false;
        try runtime_interruption.persistInterruptedTurnOnce(
            deps,
            finalization,
            job,
            null,
            null,
            completed_tool_names.items,
            &interrupted_persisted,
            finish_trace.ctx,
            within_turn_suffix.items,
            null,
            &terminal_materializing,
        );
        finish_trace.finish("interrupted");
        return;
    };
    defer if (reconstructed_context) |*snapshot| snapshot.deinit(arena);
    job.runtime_context = if (job.recovery_checkpoint) |checkpoint|
        checkpoint.user.runtime_context
    else if (job.delivery.isContinuation())
        null
    else
        try changedTurnRuntimeContext(deps, arena, job.history);
    var prepared_job = job;
    if (reconstructed_context) |snapshot| prepared_job.context_snapshot = snapshot;
    // Ordinary app turns read their admitted snapshot through the active host
    // context. A read-only capture has no active turn, so supply its owned input
    // directly rather than falling back to the host's uninitialized context.
    const static_project_context: ?[]const u8 = if (reconstructed_context) |snapshot|
        snapshot.modelVisibleBytes()
    else if (capture_request != null)
        job.context_snapshot.modelVisibleBytes()
    else
        null;
    const active_fork: ?*const review_scope.Snapshot = if (config.forked_parent_prefix != null and job.history.len == 0 and job.recovery_checkpoint == null)
        config.forked_parent_prefix
    else
        null;
    var prepared_skills: PreparedSkills = .{ .catalog = if (skill_section) |*section| section else null, .explicit = if (explicit_section) |*section| section else null, .banned_names = skill_references.banned_names };
    if (active_fork) |fork_snapshot| {
        try stable_prefix.ensureUnusedCapacity(arena, fork_snapshot.data.instructions.len);
        for (fork_snapshot.data.instructions) |instruction| {
            stable_prefix.appendAssumeCapacity(instruction);
        }
        try pinStablePrefix(agent, arena, job, &stable_prefix);
        prepared_skills.explicit = null;
    } else {
        try appendStablePromptContext(arena, deps, config, if (skill_section) |section| section.text else null, static_project_context, &stable_prefix, if (capture_request != null) agent else null);
        try pinStablePrefix(agent, arena, job, &stable_prefix);
        try runtime_context_deltas.recordInstructionDeltas(agent, arena, &.{
            .{ .key = "system_prompt", .text = config.system_prompt },
            .{ .key = "git_style", .text = git_style.effectivePrompt(config.git_style_prompt, config.workspace_root) },
            .{ .key = "output_style", .text = config.output_style_prompt },
            .{ .key = "tool_guidance", .text = config.custom_tool_guidance },
            .{ .key = "host_instructions", .text = config.host_instructions },
            .{ .key = "model_overlay", .text = config.model_prompt_overlay orelse "" },
        });
        // Later project-context and catalog changes, and this turn's matched
        // skills, join the request tail as host reminders.
        const project_context: ?[]const u8 = if (!deps.context_enabled)
            null
        else if (reconstructed_context) |snapshot| snapshot.modelVisibleBytes() else job.context_snapshot.modelVisibleBytes();
        try runtime_context_deltas.recordStableDeltas(agent, arena, project_context, if (skill_section) |section| section.text else "");
        if (prepared_skills.explicit) |section| try runtime_context_deltas.recordExplicitSkills(agent, arena, turn_id, section.text);
        prepared_skills.explicit = null;
    }
    const active_history = job.history;
    const history_messages_before = stable_prefix.items.len;
    const interrupted_turns = runtime_interruption.countInterruptedHistory(active_history);
    const partial_interrupted_closures = runtime_interruption.countPartialTextInterruptedClosures(active_history);
    const history_turn_kinds = try runtime_telemetry.formatHistoryTurnKinds(arena, active_history);
    otel.event(
        .debug,
        "history",
        "projection_start",
        finish_trace.ctx,
        "history_turns={d} gateway_messages_before={d} interrupted_turns={d} history_turn_kinds={s}",
        .{ active_history.len, history_messages_before, interrupted_turns, history_turn_kinds },
    );
    // One canonical projection for every delivery kind: a steering
    // continuation appends its own message after it instead of reshaping an
    // interrupted turn the previous request already sent.
    if (active_fork) |fork_snapshot| {
        try history_messages.appendSlice(arena, fork_snapshot.data.messages);
    } else {
        const retained_compaction_tail_end = try session_runtime.appendActiveContextHistoryChatMessagesWithRetainedEnd(
            arena,
            &history_messages,
            job.history,
            0,
        );
        try prependTrailingCompactTurnContext(arena, history_messages.items);
        try projectEmptyHistoryReplay(arena, deps.agent_stream_provider, .{ .provider = job.provider, .model = job.model }, history_messages.items);
        if (retained_compaction_tail_end > 0) {
            const stripped = try stripCompactionTailReplay(
                arena,
                history_messages.items,
                retained_compaction_tail_end,
                config.provider_capabilities.protocol,
            );
            if (stripped.ptr != history_messages.items.ptr) {
                history_messages.clearRetainingCapacity();
                try history_messages.appendSlice(arena, stripped);
            }
        }
    }
    const projected_roles = try runtime_telemetry.formatMessageRoles(arena, history_messages.items);
    otel.event(
        .debug,
        "history",
        "projection_end",
        finish_trace.ctx,
        "history_turns={d} gateway_messages={d} added_gateway_messages={d} interrupted_turns={d} history_turn_kinds={s} projected_message_roles={s} partial_interrupted_closures={d}",
        .{ active_history.len, stable_prefix.items.len + history_messages.items.len, history_messages.items.len, interrupted_turns, history_turn_kinds, projected_roles, partial_interrupted_closures },
    );
    for (job.grants) |grant| {
        try local_grants.append(arena, .{ .tool_name = grant.tool_name, .target_path = grant.target_path });
    }

    const current_user_message: ChatMessage = .{
        .role = .user,
        .content = try formatUserTurnContent(arena, job.borrowedUserTurn()),
        .images = job.images,
        .host_continuation = job.host_continuation,
    };

    var stop_state = CommonStopState{};
    processQueuedPromptLoop(
        deps,
        semantic_presentation,
        lifecycle,
        config,
        prepared_job,
        prepared_skills,
        request_capabilities,
        base_nested_terminal_advertised,
        base_nested_subagent_advertised,
        finalization,
        arena,
        turn_id,
        &stable_prefix,
        &history_messages,
        &within_turn_suffix,
        &overlay_arena_state,
        &local_grants,
        &completed_tool_names,
        &summary_accumulator,
        &finish_trace,
        &interrupted_persisted,
        current_user_message,
        &stop_state,
        agent,
        capture_request,
    ) catch |err| {
        if (capture_request != null) return err;
        if (stop_state.retained_candidate != null and
            !stop_state.terminal_materializing and
            finalization.state == .open)
        {
            runtime_finalization.finalizeRetainedCandidateFailure(
                deps,
                finalization,
                arena,
                job,
                within_turn_suffix.items,
                &summary_accumulator,
                &finish_trace,
                stop_state.retained_candidate,
                stop_state.latest_partial,
                &stop_state.terminal_materializing,
            ) catch |secondary_err| {
                if (deps.compaction_failure) |out| out.* = null;
                return secondary_err;
            };
        } else if (!stop_state.terminal_materializing and
            finalization.state == .open)
        {
            _ = runtime_finalization.finishExecutionOnlyFailureIfNeeded(
                deps,
                finalization,
                arena,
                job,
                within_turn_suffix.items,
                &summary_accumulator,
                &finish_trace,
                &stop_state.terminal_materializing,
                "error",
            ) catch |secondary_err| {
                if (deps.compaction_failure) |out| out.* = null;
                return secondary_err;
            };
        }
        return err;
    };
}

fn appendAuthorizedLookAttemptIds(
    alloc: Allocator,
    settled_ids: *std.ArrayList(usize),
    call: ToolCall,
    catalog: []const types.ImageAttachment,
) !bool {
    if (!std.mem.eql(u8, call.name, "look") or
        call.argument_integrity != .valid or
        call.provenance != .reirin_local)
    {
        return false;
    }
    const request = runtime_look_contracts.parse_look_request(
        alloc,
        call.arguments_json,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer request.deinit(alloc);
    const image_ids = request.image_ids() orelse return false;
    const authorized = image_attachments.resolve_authorized_images(
        alloc,
        catalog,
        image_ids,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer mem_utils.free(alloc, authorized);

    var missing_count: usize = 0;
    for (image_ids) |image_id| {
        if (!containsImageId(settled_ids.items, image_id)) missing_count += 1;
    }
    try settled_ids.ensureUnusedCapacity(alloc, missing_count);

    for (image_ids) |image_id| {
        if (!containsImageId(settled_ids.items, image_id)) {
            settled_ids.appendAssumeCapacity(image_id);
        }
    }
    return true;
}

fn containsImageId(image_ids: []const usize, candidate: usize) bool {
    for (image_ids) |image_id| {
        if (image_id == candidate) return true;
    }
    return false;
}

fn buildReviewTurnContext(
    config: Config,
    model: []const u8,
    root_user_intent_context: []const u8,
    current_turn_messages: []const ChatMessage,
    pending_assistant: ChatMessage,
    credential: types.CredentialLease,
    target_call_id: []const u8,
    review_attempt_available: bool,
    trace_ctx: TraceContext,
) permission_auto_classifier.ReviewTurnContext {
    const trusted_root_context = auto_classifier_context.rootUserRequestContext(
        root_user_intent_context,
    ) orelse "";
    return .{
        .model = model,
        .pending_assistant = pending_assistant,
        .credential = credential,
        .target_call_id = target_call_id,
        .review_attempt_available = review_attempt_available,
        .origin = switch (config.origin) {
            .root => .root,
            .subagent => .subagent,
        },
        .trusted_root_context = trusted_root_context,
        .current_turn_untrusted_messages = current_turn_messages,
        .trace_ctx = trace_ctx,
    };
}

fn permissionDeniedModelOutput(
    alloc: Allocator,
    tool_name: []const u8,
    reason: types.ToolPermissionDenialReason,
    outcome: command_admission.PermissionOutcome,
) ![]u8 {
    return switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => tool_result_errors.toolReviewHeldJson(
            alloc,
            tool_name,
            reason,
            if (outcome.auto_review_result) |result| result.rationale else null,
            outcome.auto_review_failure,
        ),
        .user_denied, .auto_denied, .policy_denied, .permission_required => tool_result_errors.toolPermissionDeniedJson(
            alloc,
            tool_name,
            reason,
        ),
    };
}

fn activeCredentialLease(
    secret_value: []const u8,
    job: QueuedPrompt,
) types.CredentialLease {
    if (job.credential_source == .host_managed) return .host_managed;
    return .{ .direct = .{
        .secret_bytes = secret_value,
        .source = job.credential_source,
        .account_id = job.account_id,
    } };
}

fn reviewFeedbackMemory(reason: types.ToolPermissionDenialReason, output: []const u8) ?types.ToolResultMemory {
    return switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => .{
            .review_feedback = true,
            .output_bytes = output.len,
            .stored_output_bytes = output.len,
        },
        .user_denied, .auto_denied, .policy_denied, .permission_required => null,
    };
}

fn appendTrustedPermissionFeedback(
    alloc: Allocator,
    feedback: *std.ArrayList([]const u8),
    messages: []const ChatMessage,
) !void {
    for (messages) |message| {
        if (message.role != .user or !message.permission_feedback) continue;
        const content = message.content orelse continue;
        if (content.len > 0) try feedback.append(alloc, content);
    }
}

fn buildToolExecutionRootUserContext(
    alloc: Allocator,
    root_user_context: []const u8,
    within_turn_suffix: []const ChatMessage,
    pending_user_suffix: []const ChatMessage,
) ![]u8 {
    var trusted_permission_feedback: std.ArrayList([]const u8) = .empty;
    defer trusted_permission_feedback.deinit(alloc);
    try appendTrustedPermissionFeedback(alloc, &trusted_permission_feedback, within_turn_suffix);
    try appendTrustedPermissionFeedback(alloc, &trusted_permission_feedback, pending_user_suffix);
    const current_context = try auto_classifier_context.buildCurrentRootUserContext(alloc, root_user_context, within_turn_suffix);
    const owns_context = current_context.ptr != root_user_context.ptr;
    if (trusted_permission_feedback.items.len == 0) {
        return if (owns_context) @constCast(current_context) else try mem_utils.dupe(alloc, current_context);
    }
    defer if (owns_context) mem_utils.free(alloc, current_context);
    return auto_classifier_context.buildToolExecutionRootUserContext(
        alloc,
        current_context,
        trusted_permission_feedback.items,
    );
}

const ImageRoute = enum {
    native,
    fallback,
    unavailable,
};

const VisionPolicy = struct {
    route: ImageRoute,
    mode: runtime_gateway_step.LookToolMode,
};

fn visionPolicy(
    image_input_support: model_capabilities.ImageInputSupport,
    fallback_available: bool,
    tool_registered: bool,
    pending_images: bool,
) VisionPolicy {
    return switch (image_input_support) {
        .native => .{ .route = .native, .mode = .unavailable },
        // A cold catalog says nothing about the independent vision_model
        // route. Keep that configured fallback available across resume rather
        // than treating unknown main-model image support as a missing route.
        .unknown, .non_native => if (!fallback_available or !tool_registered)
            .{ .route = .unavailable, .mode = .unavailable }
        else
            .{
                .route = .fallback,
                .mode = if (pending_images) .required else .optional,
            },
    };
}

test "vision policy keeps image route and tool visibility coherent" {
    const cases = [_]struct {
        image_input_support: model_capabilities.ImageInputSupport,
        fallback_available: bool,
        tool_registered: bool,
        pending_images: bool,
        expected_route: ImageRoute,
        expected_mode: runtime_gateway_step.LookToolMode,
    }{
        .{ .image_input_support = .native, .fallback_available = true, .tool_registered = true, .pending_images = true, .expected_route = .native, .expected_mode = .unavailable },
        .{ .image_input_support = .native, .fallback_available = false, .tool_registered = false, .pending_images = false, .expected_route = .native, .expected_mode = .unavailable },
        .{ .image_input_support = .non_native, .fallback_available = true, .tool_registered = true, .pending_images = true, .expected_route = .fallback, .expected_mode = .required },
        .{ .image_input_support = .non_native, .fallback_available = true, .tool_registered = true, .pending_images = false, .expected_route = .fallback, .expected_mode = .optional },
        .{ .image_input_support = .non_native, .fallback_available = false, .tool_registered = true, .pending_images = true, .expected_route = .unavailable, .expected_mode = .unavailable },
        .{ .image_input_support = .non_native, .fallback_available = true, .tool_registered = false, .pending_images = false, .expected_route = .unavailable, .expected_mode = .unavailable },
        .{ .image_input_support = .unknown, .fallback_available = true, .tool_registered = true, .pending_images = true, .expected_route = .fallback, .expected_mode = .required },
        .{ .image_input_support = .unknown, .fallback_available = true, .tool_registered = true, .pending_images = false, .expected_route = .fallback, .expected_mode = .optional },
        .{ .image_input_support = .unknown, .fallback_available = false, .tool_registered = true, .pending_images = true, .expected_route = .unavailable, .expected_mode = .unavailable },
        .{ .image_input_support = .unknown, .fallback_available = true, .tool_registered = false, .pending_images = false, .expected_route = .unavailable, .expected_mode = .unavailable },
    };

    for (cases) |case| {
        const policy = visionPolicy(
            case.image_input_support,
            case.fallback_available,
            case.tool_registered,
            case.pending_images,
        );
        try std.testing.expectEqual(case.expected_route, policy.route);
        try std.testing.expectEqual(case.expected_mode, policy.mode);
        try std.testing.expect((policy.route == .fallback) == (policy.mode != .unavailable));
    }

    const support_values = [_]model_capabilities.ImageInputSupport{
        .unknown,
        .non_native,
        .native,
    };
    const boolean_values = [_]bool{ false, true };
    for (support_values) |support| {
        for (boolean_values) |fallback_available| {
            for (boolean_values) |tool_registered| {
                for (boolean_values) |pending_images| {
                    const policy = visionPolicy(
                        support,
                        fallback_available,
                        tool_registered,
                        pending_images,
                    );
                    try std.testing.expect((policy.route == .fallback) == (policy.mode != .unavailable));
                    if (support == .native) {
                        try std.testing.expectEqual(ImageRoute.native, policy.route);
                        try std.testing.expectEqual(runtime_gateway_step.LookToolMode.unavailable, policy.mode);
                    }
                    if (support != .native and fallback_available and tool_registered) {
                        try std.testing.expectEqual(ImageRoute.fallback, policy.route);
                        try std.testing.expectEqual(if (pending_images) runtime_gateway_step.LookToolMode.required else .optional, policy.mode);
                    }
                    if (!fallback_available or !tool_registered) {
                        try std.testing.expect(policy.mode == .unavailable or support == .native);
                    }
                }
            }
        }
    }
}

/// Strips stale reasoning replay ONLY from retained tail assistant messages
/// crossing a compaction checkpoint boundary (where KV-cache is already being
/// rebuilt), leaving visible text, tool calls, tool results, normal turns, and
/// post-compaction active steps untouched.
pub fn stripCompactionTailReplay(
    alloc: Allocator,
    messages: []const ChatMessage,
    strip_end: usize,
    protocol: ?configured_provider.Protocol,
) ![]const ChatMessage {
    const prefix_end = @min(strip_end, messages.len);
    if (prefix_end == 0 or protocol == null) return messages;
    var needs_strip = false;
    for (messages[0..prefix_end]) |message| {
        if (message.role == .assistant) if (message.provider_replay) |replay| {
            if (runtime_execution_memory.shouldStripCompactionTailReplay(protocol, replay)) {
                needs_strip = true;
                break;
            }
        };
    }
    if (!needs_strip) return messages;

    var out: std.ArrayList(ChatMessage) = try .initCapacity(alloc, messages.len);
    errdefer out.deinit(alloc);
    for (messages[0..prefix_end]) |message| {
        if (message.role == .assistant) if (message.provider_replay) |replay| {
            if (runtime_execution_memory.shouldStripCompactionTailReplay(protocol, replay)) {
                var stripped = message;
                stripped.provider_replay = null;
                if (stripped.tool_calls.len == 0 and (stripped.content == null or stripped.content.?.len == 0)) continue;
                out.appendAssumeCapacity(stripped);
                continue;
            }
        };
        out.appendAssumeCapacity(message);
    }
    out.appendSliceAssumeCapacity(messages[prefix_end..]);
    return out.toOwnedSlice(alloc);
}

fn buildProviderPromptForCompactionWindow(
    alloc: Allocator,
    stable_prefix: []const ChatMessage,
    ephemeral_overlay: []const ChatMessage,
    durable_history: []const ChatMessage,
    current_user_message: ChatMessage,
    within_turn_suffix: []const ChatMessage,
    handoff: ?ChatMessage,
    retained_history_tail: []const ChatMessage,
    compacted_suffix_len: usize,
    compacted_suffix_replay_strip_end: usize,
    protocol: ?configured_provider.Protocol,
) !ProviderPromptProjection {
    if (handoff == null) {
        const prompt = try runtime_prompt_context.buildProviderPrompt(
            alloc,
            stable_prefix,
            ephemeral_overlay,
            durable_history,
            current_user_message,
            within_turn_suffix,
        );
        return .{
            .instructions = prompt.instructions,
            .messages = prompt.messages,
            .current_user_index = durable_history.len,
        };
    }
    const stripped_history_tail = try stripCompactionTailReplay(
        alloc,
        retained_history_tail,
        retained_history_tail.len,
        protocol,
    );
    defer if (stripped_history_tail.ptr != retained_history_tail.ptr) alloc.free(stripped_history_tail);

    const suffix_start = @min(compacted_suffix_len, within_turn_suffix.len);
    const active_suffix = within_turn_suffix[suffix_start..];
    const suffix_strip_count = compacted_suffix_replay_strip_end -| suffix_start;
    const stripped_suffix = try stripCompactionTailReplay(
        alloc,
        active_suffix,
        suffix_strip_count,
        protocol,
    );
    defer if (stripped_suffix.ptr != active_suffix.ptr) alloc.free(stripped_suffix);

    var compacted_history: std.ArrayList(ChatMessage) = .empty;
    defer compacted_history.deinit(alloc);
    try compacted_history.append(alloc, handoff.?);
    try compacted_history.appendSlice(alloc, stripped_history_tail);
    const prompt = try runtime_prompt_context.buildProviderPrompt(
        alloc,
        stable_prefix,
        ephemeral_overlay,
        compacted_history.items,
        current_user_message,
        stripped_suffix,
    );
    return .{
        .instructions = prompt.instructions,
        .messages = prompt.messages,
        .current_user_index = 1 + stripped_history_tail.len,
    };
}

fn latestCompactionCount(history: []const HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| {
        if (turn == .compacted_summary) {
            count = @max(count, turn.compacted_summary.compaction_count);
        }
    }
    return count;
}

/// A snapcompact handoff carries its archive as images. A model without native
/// image input cannot read them, so the pages are dropped from the request
/// (history keeps them) and the guide says they are unavailable. Borrows
/// `messages` when no handoff has frames; otherwise returns an arena copy.
fn stripHandoffFrames(arena: Allocator, messages: []const ChatMessage) ![]const ChatMessage {
    const has_frames = for (messages) |message| {
        if (message.context_origin == .handoff and message.images.len > 0) break true;
    } else false;
    if (!has_frames) return messages;
    const projected = try arena.dupe(ChatMessage, messages);
    for (projected) |*message| {
        if (message.context_origin != .handoff or message.images.len == 0) continue;
        message.images = &.{};
        message.content = try std.mem.concat(arena, u8, &.{ message.content orelse "", types.snapcompact_frames_unavailable_note });
    }
    otel.log(.debug, "context_compaction", .{}, "snapcompact frames withheld reason=no_native_image_input", .{});
    return projected;
}

fn commitContextCompaction(
    deps: *const AgentRuntimeDeps,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    if (deps.commit_context_compaction) |effect| {
        return effect.commit(deps.ctx, summary, active_prefix, retained_from);
    }
    if (active_prefix != null or retained_from != null) return error.ContextCompactionUnavailable;
    return deps.propagate_history_turn(deps.ctx, .{ .compacted_summary = summary });
}

fn reconstructProjectContext(
    alloc: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    job: QueuedPrompt,
) !?context_contract.GatheredContextSnapshot {
    if (!deps.context_enabled) return null;
    var retained = try tool_preparation.retainedContextTargets(
        alloc,
        job.history,
        if (job.recovery_checkpoint) |checkpoint| checkpoint.execution else null,
        config.workspace_root,
        deps.tool_registry,
        config.cancel_flag,
    );
    defer retained.deinit(alloc);
    if (retained.items.len == 0) return null;
    const registry = deps.context_registry orelse return error.ContextRegistryUnavailable;
    var targets: std.ArrayList(context_contract.ApplicableTarget) = .empty;
    defer targets.deinit(alloc);
    const prior = job.context_snapshot.evaluated_endpoints;
    for (prior[0..@min(prior.len, 128)]) |endpoint| {
        try targets.append(alloc, .{ .path = endpoint, .kind = .directory });
    }
    const image_targets = try context_contract.applicableTargetsForImages(alloc, job.images);
    defer if (image_targets.len > 0) mem_utils.free(alloc, image_targets);
    try targets.appendSlice(alloc, image_targets[0..@min(image_targets.len, 32)]);
    try targets.appendSlice(alloc, retained.items);
    if (config.cancel_flag.load(.seq_cst)) return error.Cancelled;
    var snapshot = try registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = config.workspace_root,
        .access_scope = config.access_scope,
        .targets = targets.items,
        .bounded_reconstruction = true,
        .context_limits = config.context_limits,
    });
    errdefer snapshot.deinit(alloc);
    if (config.cancel_flag.load(.seq_cst)) return error.Cancelled;
    for (snapshot.notices) |notice| try deps.pushContextNotice(notice);
    otel.log(.info, "context", .{}, "reconstructed retained_targets={d} delivered_sources={d} bytes={d}", .{ retained.items.len, snapshot.delivered_sources.len, snapshot.modelVisibleBytes().len });
    return snapshot;
}

fn appendStablePromptContext(
    alloc: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    skill_catalog_text: ?[]const u8,
    project_context: ?[]const u8,
    messages: *std.ArrayList(ChatMessage),
    capture_agent: ?*runtime_agent.Agent,
) !void {
    for ([_][]const u8{
        config.system_prompt,
        git_style.effectivePrompt(config.git_style_prompt, config.workspace_root),
        config.language.instruction() orelse "",
        config.custom_tool_guidance,
        skill_catalog_text orelse "",
        config.host_instructions,
    }) |content| {
        if (content.len > 0) try messages.append(alloc, .{ .role = .system, .content = content });
    }
    if (config.origin == .root and config.computer_use and tool_projection.computerUseAvailable(config.advertised_tool_names)) {
        try messages.append(alloc, .{ .role = .system, .content = computer_use_guidance });
    }
    if (config.origin == .root and tool_projection.visualAvailable(config.advertised_tool_names)) {
        try messages.append(alloc, .{ .role = .system, .content = visual_guidance });
    }
    if (config.model_prompt_overlay) |overlay| {
        try messages.append(alloc, .{ .role = .system, .content = overlay });
    }
    if (capture_agent != null and deps.capture_static_context != null) {
        try deps.capture_static_context.?(deps.ctx, alloc, project_context, messages, capture_agent.?);
    } else if (deps.append_static_context) |append| {
        try append(deps.ctx, alloc, project_context, messages);
    } else if (project_context) |content| {
        const registry = deps.context_registry orelse return error.ContextRegistryUnavailable;
        try registry.appendDefaultStatic(.{ .project_context = content }, alloc, messages);
    }
    // The reply style goes last so it sits closest to the conversation and is
    // not outweighed by the longer guidance above it.
    if (config.output_style_prompt.len > 0) {
        try messages.append(alloc, .{ .role = .system, .content = config.output_style_prompt });
    }
}

test "stable computer use guidance requires actual root computer tool availability" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        enabled: bool = true,
        names: []const []const u8 = &.{},
        origin: runtime_config.TurnOrigin = .root,
        expected: bool = false,
    }{
        .{},
        .{ .enabled = false },
        .{ .names = &.{"shell"} },
        .{ .names = &.{"desktop"}, .expected = true },
        .{ .names = &.{"computer"}, .expected = true },
        .{ .names = &.{"desktop"}, .enabled = false },
        .{ .names = &.{"desktop"}, .origin = .subagent },
    };
    for (cases) |case| {
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Finished." }});
        defer gateway.deinit();
        var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake_deps.deinit();
        var fixture: support.PromptFixture = .{};
        var config = fixture.config();
        config.computer_use = case.enabled;
        config.advertised_tool_names = case.names;
        var advertised_function: [1]model_tool_schema.FunctionSchema = undefined;
        config.advertised_functions = if (case.names.len > 0) blk: {
            advertised_function[0] = .{ .name = case.names[0], .description = "Computer guidance fixture tool." };
            break :blk &advertised_function;
        } else &.{};
        config.origin = case.origin;
        try support.runFakePrompt(&gateway, &fake_deps, config, fixture.job());
        try support.expectGatewayPromptTextCount(&gateway, 0, computer_use_guidance, if (case.expected) 1 else 0);
    }
}

test "stable visual guidance requires actual root visual tool availability" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        names: []const []const u8 = &.{},
        origin: runtime_config.TurnOrigin = .root,
        expected: bool = false,
    }{
        .{},
        .{ .names = &.{"shell"} },
        .{ .names = &.{"visual"}, .expected = true },
        .{ .names = &.{"visual"}, .origin = .subagent },
    };
    for (cases) |case| {
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Finished." }});
        defer gateway.deinit();
        var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake_deps.deinit();
        var fixture: support.PromptFixture = .{};
        var config = fixture.config();
        config.advertised_tool_names = case.names;
        var advertised_function: [1]model_tool_schema.FunctionSchema = undefined;
        config.advertised_functions = if (case.names.len > 0) blk: {
            advertised_function[0] = .{ .name = case.names[0], .description = "Visual guidance fixture tool." };
            break :blk &advertised_function;
        } else &.{};
        config.origin = case.origin;
        try support.runFakePrompt(&gateway, &fake_deps, config, fixture.job());
        try support.expectGatewayPromptTextCount(&gateway, 0, visual_guidance, if (case.expected) 1 else 0);
    }
}

/// Replaces the freshly built stable system messages with the copy pinned
/// for this conversation, so mid-session setting changes cannot alter them;
/// those arrive as host reminders instead. The agent re-pins after history
/// is cleared or replaced (new session, resume, compaction) or when the
/// provider or model changes. Copies into `arena` because a compaction later
/// in this turn may release the pinned storage.
fn pinStablePrefix(
    agent: *runtime_agent.Agent,
    arena: Allocator,
    job: QueuedPrompt,
    stable_prefix: *std.ArrayList(ChatMessage),
) !void {
    const pinned = try agent.pinStablePrefix(std.heap.c_allocator, job.provider.label(), job.model, stable_prefix.items);
    stable_prefix.clearRetainingCapacity();
    try stable_prefix.ensureUnusedCapacity(arena, pinned.len);
    for (pinned) |message| {
        stable_prefix.appendAssumeCapacity(.{
            .role = message.role,
            .content = if (message.content) |content| try mem_utils.dupe(arena, content) else null,
        });
    }
}

const CompactionContinuation = struct {
    request: agent_stream_provider.RequestData,
    handoff_message_index: usize,

    /// Measures the continuation with `handoff` (and its snapcompact frames)
    /// in the checkpoint slot. Image payload bytes are not text, so each frame
    /// is priced at `frame_tokens` on top of the serialized text estimate.
    fn measure(
        self: CompactionContinuation,
        alloc: Allocator,
        provider: agent_stream_provider.Provider,
        handoff: []const u8,
        frames: []const types.ImageAttachment,
        frame_tokens: usize,
    ) !runtime_prompt_context.RequestCost {
        const messages = try alloc.dupe(ChatMessage, self.request.messages);
        defer mem_utils.free(alloc, messages);
        std.debug.assert(messages[self.handoff_message_index].role == .user);
        messages[self.handoff_message_index].content = handoff;
        messages[self.handoff_message_index].images = frames;
        var candidate = self.request;
        candidate.messages = messages;
        const body = (try provider.buildRequest(alloc, candidate)) orelse
            return error.ContextCompactionUnavailable;
        defer mem_utils.free(alloc, body);
        var cost = try runtime_prompt_context.measureProviderRequest(std.heap.c_allocator, body, candidate);
        cost.estimated_input_tokens +|= frames.len *| frame_tokens;
        return cost;
    }
};

const CompactionHandoffMeter = struct {
    continuation: CompactionContinuation,
    provider: agent_stream_provider.Provider,
    fixed_tokens: usize,
    /// The last measured candidate. Building and pricing the continuation
    /// serializes the whole request, so validation reuses the final
    /// measurement of an unchanged handoff instead of repeating it.
    last: ?struct { key: []u8, cost: runtime_prompt_context.RequestCost } = null,

    fn deinit(self: *@This()) void {
        if (self.last) |last| mem_utils.free(std.heap.c_allocator, last.key);
        self.last = null;
    }

    /// Caller owns the key: handoff text, then each frame's id and digest.
    fn key(alloc: Allocator, handoff: []const u8, frames: []const types.ImageAttachment, frame_tokens: usize) !?[]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer mem_utils.deinitWriter(&out);
        try out.writer.print("{d}:{d}\n", .{ frame_tokens, handoff.len });
        try out.writer.writeAll(handoff);
        for (frames) |frame| {
            const digest = frame.snapshot_sha256 orelse {
                mem_utils.deinitWriter(&out);
                return null;
            };
            try out.writer.print("\n{d}:{s}", .{ frame.id, digest });
        }
        return try out.toOwnedSlice();
    }

    fn cost(self: *@This(), alloc: Allocator, handoff: []const u8, frames: []const types.ImageAttachment, frame_tokens: usize) !runtime_prompt_context.RequestCost {
        const owned_key = try key(std.heap.c_allocator, handoff, frames, frame_tokens);
        if (owned_key) |candidate| if (self.last) |last| if (std.mem.eql(u8, last.key, candidate)) {
            mem_utils.free(std.heap.c_allocator, candidate);
            return last.cost;
        };
        errdefer if (owned_key) |candidate| mem_utils.free(std.heap.c_allocator, candidate);
        const measured = try self.continuation.measure(alloc, self.provider, handoff, frames, frame_tokens);
        self.deinit();
        if (owned_key) |candidate| self.last = .{ .key = candidate, .cost = measured };
        return measured;
    }

    fn measure(raw: *anyopaque, alloc: Allocator, handoff: []const u8, frames: []const types.ImageAttachment, frame_tokens: usize) !usize {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const measured = try self.cost(alloc, handoff, frames, frame_tokens);
        return measured.estimated_input_tokens -| self.fixed_tokens;
    }
};

pub const RetainedCompactionWindow = struct {
    source: []ChatMessage,
    retained_history: []HistoryTurn,
    retained_messages: []ChatMessage,
    cut: types.ContextHistoryCut,
    newest_exchange_tokens: usize,
    retained_tokens: usize,

    pub fn refine_budget(
        self: RetainedCompactionWindow,
        alloc: Allocator,
        provider: agent_stream_provider.Provider,
        continuation: CompactionContinuation,
        capabilities: model_capabilities.Capabilities,
        source_tokens: usize,
        target: *usize,
    ) !bool {
        if (target.* == 0) return false;
        const fixed_cost = try continuation.measure(alloc, provider, "", &.{}, 0);
        const plan = runtime_prompt_context.planCompaction(.{
            .trigger = .manual,
            .capabilities = capabilities,
            .request_tokens = source_tokens,
            .source_tokens = source_tokens,
            .protected_tokens = fixed_cost.estimated_input_tokens,
            .newest_exchange_tokens = self.newest_exchange_tokens,
        });
        if (plan.accepted_handoff_tokens != null) return false;
        target.* = if (self.retained_tokens <= self.newest_exchange_tokens) 0 else target.* / 2;
        otel.log(.debug, "context_compaction", .{}, "refine retained_tokens={d} protected_tokens={d} next_target={d}", .{ self.retained_tokens, fixed_cost.estimated_input_tokens, target.* });
        return true;
    }
};

pub fn prepareRetainedCompactionWindow(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    capabilities: model_capabilities.Capabilities,
    source_tokens: usize,
    provider: agent_stream_provider.Provider,
    provider_selection: model_provider.ProviderSelection,
    options: struct {
        target: ?usize = null,
    },
) !RetainedCompactionWindow {
    var combined: std.ArrayList(HistoryTurn) = .empty;
    try combined.appendSlice(arena, history);
    if (active) |turn| try combined.append(arena, .{ .assistant = turn });
    const selection: runtime_prompt_context.RetainedContext = if (options.target != null and options.target.? == 0) .{
        .cut = .{ .turns = session_runtime.rawHistoryTurnCount(combined.items) },
        .newest_exchange_tokens = 0,
        .estimated_tokens = 0,
    } else runtime_prompt_context.selectRecentContext(
        combined.items,
        options.target orelse runtime_prompt_context.recentContextTarget(capabilities, source_tokens),
        runtime_prompt_context.usableInputTokens(capabilities),
        .{ .provider = provider_selection, .reject_oversized_tool_step = true },
    );
    var cut = selection.cut;
    if (active) |turn| {
        const active_index = session_runtime.rawHistoryTurnCount(history);
        if (cut.turns > active_index) cut = .{
            .turns = active_index,
            .tool_steps = turn.execution.tool_steps.len,
            .steering = turn.execution.steering.len,
        };
    }
    const older = try session_runtime.contextHistoryRange(arena, combined.items, .{}, cut);
    var source: std.ArrayList(ChatMessage) = .empty;
    var index = history.len;
    while (index > 0 and older.len > 0) {
        index -= 1;
        if (history[index] == .compacted_summary and std.mem.startsWith(u8, history[index].compacted_summary.summary, types.context_handoff_open)) {
            try session_runtime.appendHistoryChatMessages(arena, &source, history[index .. index + 1]);
            break;
        }
    }
    try session_runtime.appendHistoryChatMessages(arena, &source, older);
    const tail = try retainCompactionTail(arena, history, cut, provider, provider_selection);
    return .{
        .source = source.items,
        .retained_history = tail.retained_history,
        .retained_messages = tail.retained_messages,
        .cut = cut,
        .newest_exchange_tokens = selection.newest_exchange_tokens,
        .retained_tokens = selection.estimated_tokens,
    };
}

pub const RetainedCompactionTail = struct {
    retained_history: []HistoryTurn,
    retained_messages: []ChatMessage,
};

pub fn retainCompactionTail(
    arena: Allocator,
    history: []const HistoryTurn,
    cut: types.ContextHistoryCut,
    provider: agent_stream_provider.Provider,
    provider_selection: model_provider.ProviderSelection,
) !RetainedCompactionTail {
    const retained = try session_runtime.contextHistoryRange(arena, history, cut, null);
    var messages: std.ArrayList(ChatMessage) = .empty;
    try session_runtime.appendHistoryChatMessages(arena, &messages, retained);
    try projectEmptyHistoryReplay(arena, provider, provider_selection, messages.items);
    return .{ .retained_history = retained, .retained_messages = messages.items };
}

test "retained context ends an unfinished turn at its completed exchange" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const calls = [_]types.ToolCall{.{ .id = "large-write", .name = "write_file", .arguments_json = "x" ** 32_000 }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("large-write"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("written"),
        .output_bytes = 7,
        .stored_output_bytes = 7,
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("write once") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = @constCast(&steps) },
    };
    const capabilities = model_capabilities.Capabilities{ .context_window = 4_000 };
    const active = try prepareRetainedCompactionWindow(arena_state.allocator(), &.{}, turn, capabilities, 9_000, agent_stream_provider.unavailable_provider, .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "fixture-model" }, .{});
    try std.testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1 }, active.cut);
    try std.testing.expectEqual(@as(usize, 3), active.source.len);
    try std.testing.expectEqual(@as(usize, 0), active.retained_messages.len);
    const saved = try prepareRetainedCompactionWindow(arena_state.allocator(), &.{.{ .assistant = turn }}, null, capabilities, 9_000, agent_stream_provider.unavailable_provider, .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "fixture-model" }, .{});
    try std.testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, saved.cut);
    try std.testing.expectEqual(@as(usize, 0), saved.retained_messages.len);
}

/// Builds arena-owned fixed request inputs for manual compaction without
/// starting a model turn. The empty user message is the checkpoint slot.
pub fn prepareManualCompactionContinuation(
    arena: Allocator,
    deps: *const AgentRuntimeDeps,
    config: Config,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) !CompactionContinuation {
    var stable_prefix: std.ArrayList(ChatMessage) = .empty;
    const skill_section = try prepareSkillCatalog(arena, deps, config, capabilities.context_window);
    try appendStablePromptContext(arena, deps, config, if (skill_section) |section| section.text else null, null, &stable_prefix, null);
    var overlay: std.ArrayList(ChatMessage) = .empty;
    try deps.append_runtime_context(deps.ctx, arena, &overlay);
    const projection = try build_provider_prompt_with_response_language_control(
        arena,
        stable_prefix.items,
        overlay.items,
        &.{},
        .{ .role = .user, .content = "" },
        &.{},
        config.origin,
        config.guide_response_language,
        null,
        &.{},
        0,
        0,
        config.provider_capabilities.protocol,
    );
    const provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, config.effort, config.fast_mode);
    return .{
        .request = .{
            .model = model,
            .instructions = projection.instructions.items,
            .messages = projection.messages.items,
            .tools = .{
                .registry = deps.tool_registry,
                .advertised_names = config.advertised_tool_names,
                .advertised_functions = config.advertised_functions,
            },
            .tool_choice = .auto,
            .provider_options = provider_options,
            .budget = .{ .cancel_flag = config.cancel_flag },
        },
        .handoff_message_index = projection.current_user_index,
    };
}

test "manual compaction fixed context measures prepared skills and host instructions" {
    const alloc = std.testing.allocator;
    const support = @import("tests/support.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_deps = support.FakeAgentRuntimeDeps.init(alloc);
    defer test_deps.deinit();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var deps = test_deps.deps();
    deps.agent_stream_provider = gateway.provider();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.host_instructions = "HOST_COMPACTION_INSTRUCTIONS";
    config.skill_catalog = .{ .skills = &.{.{
        .name = "compaction-workflow",
        .description = "workflow description " ** 100,
        .path = "/skills/compaction-workflow",
        .source = .global_reirin,
    }} };
    const small = try prepareManualCompactionContinuation(arena, &deps, config, "fixture/model", .{ .context_window = 8_000 });
    const body = (try deps.agent_stream_provider.buildRequest(arena, small.request)).?;
    try std.testing.expect(std.mem.find(u8, body, "available_skills") != null);
    try std.testing.expect(std.mem.find(u8, body, "compaction-workflow") != null);
    try std.testing.expect(std.mem.find(u8, body, "HOST_COMPACTION_INSTRUCTIONS") != null);
    const measured = try small.measure(arena, deps.agent_stream_provider, "", &.{}, 0);
    try std.testing.expectEqual(try runtime_prompt_context.measureProviderRequest(arena, body, small.request), measured);
    const large = try prepareManualCompactionContinuation(arena, &deps, config, "fixture/model", .{ .context_window = 1_000_000 });
    const large_cost = try large.measure(arena, deps.agent_stream_provider, "", &.{}, 0);
    try std.testing.expect(large_cost.estimated_input_tokens > measured.estimated_input_tokens);
    config.skill_catalog = .{ .skills = &.{} };
    config.host_instructions = "";
    const without = try prepareManualCompactionContinuation(arena, &deps, config, "fixture/model", .{ .context_window = 8_000 });
    const without_cost = try without.measure(arena, deps.agent_stream_provider, "", &.{}, 0);
    try std.testing.expect(measured.estimated_input_tokens > without_cost.estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 0), gateway.index);
    try std.testing.expectEqual(@as(usize, 0), test_deps.capability_queries.items.len);
}

pub const ContextCompactionTransactionRequest = struct {
    trigger: runtime_prompt_context.CompactionTrigger,
    automatic_enabled: bool = true,
    automatic_trigger_tokens: ?usize = null,
    operation_id: ?compaction_activity.OperationId = null,
    activity_origin: ?compaction_activity.Origin = null,
    failure_provenance: ?*?compaction_activity.ErrorProvenance = null,
    provider: model_provider.ProviderId,
    working_capabilities: model_capabilities.Capabilities,
    request_tokens: usize,
    source_tokens: usize,
    continuation: CompactionContinuation,
    /// Main model-visible request, before installing the compacted handoff.
    summary_prefix: ?agent_stream_provider.RequestData = null,
    summary_boundary: []const u8 = "",
    active_prefix: ?types.AssistantHistoryTurn = null,
    retained_from: ?types.ContextHistoryCut = null,
    newest_exchange_tokens: usize = 0,
    source_messages: []ChatMessage,
    uncertain_source_message_count: usize = 0,
    result_storage: runtime_context_compaction.ResultStorage,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    retry_count: usize,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: TraceContext,
    removed_turn_count: usize,
    compaction_count: usize,
    /// Handoff uses one full-source model request. Native snapcompact renders
    /// frames while they fit, then converts the full archive to text.
    compaction_strategy: compaction_strategy.Strategy = .summary,
    /// What snapcompact does with the oldest history that does not fit.
    snapcompact_overflow: snapcompact_overflow.Policy = .summarize,
    /// Wire protocol of `provider`, for the snapcompact billing family.
    provider_protocol: ?configured_provider.Protocol = null,
};

pub const ContextCompactionTransactionResult = struct {
    compacted: runtime_context_compaction.Result,
    accepted_tokens: usize,

    pub fn deinit(self: *ContextCompactionTransactionResult, alloc: Allocator) void {
        self.compacted.deinit(alloc);
        self.* = undefined;
    }
};

pub fn compactContextTransaction(
    alloc: Allocator,
    deps: *const AgentRuntimeDeps,
    request: ContextCompactionTransactionRequest,
) !?ContextCompactionTransactionResult {
    if (request.failure_provenance) |out| out.* = null;
    const operation_id = if (deps.compaction_activity) |effect|
        request.operation_id orelse effect.begin(deps.ctx, request.activity_origin orelse if (request.trigger == .manual) .manual else .automatic, request.trace_ctx.turn_id)
    else
        null;
    var stage: compaction_activity.Stage = .preparation;
    if (operation_id) |id| deps.compaction_activity.?.running(deps.ctx, id, stage);
    var compaction_span = otel.startSpan("reirin.compaction", request.trace_ctx, .internal);
    defer {
        compaction_span.attr("reirin.trigger", @tagName(request.trigger));
        compaction_span.attr("reirin.strategy", @tagName(request.compaction_strategy));
        compaction_span.attr("reirin.stage", @tagName(stage));
        compaction_span.attr("reirin.source_tokens", request.source_tokens);
        compaction_span.end();
    }
    errdefer |err| compaction_span.fail(@errorName(err));
    errdefer |err| {
        if (err == error.Cancelled) {
            otel.event(.info, "context_compaction", "transaction_failed", request.trace_ctx, "stage={s} trigger={s} err={s}", .{ @tagName(stage), @tagName(request.trigger), @errorName(err) });
        } else {
            otel.event(.err, "context_compaction", "transaction_failed", request.trace_ctx, "stage={s} trigger={s} err={s}", .{ @tagName(stage), @tagName(request.trigger), @errorName(err) });
        }
        if (operation_id) |id| {
            deps.compaction_activity.?.settle(deps.ctx, id, compaction_activity.failure(err, stage, request.cancel_flag.load(.seq_cst)));
            if (request.failure_provenance) |out| out.* = .{ .operation_id = id, .turn_id = request.trace_ctx.turn_id, .err = err };
        }
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    var plan_input = runtime_prompt_context.CompactionPlanInput{
        .trigger = request.trigger,
        .automatic_enabled = request.automatic_enabled,
        .automatic_trigger_tokens = request.automatic_trigger_tokens,
        .capabilities = request.working_capabilities,
        .request_tokens = request.request_tokens,
        .source_tokens = request.source_tokens,
        .newest_exchange_tokens = request.newest_exchange_tokens,
    };
    const initial_plan = runtime_prompt_context.planCompaction(plan_input);
    if (initial_plan.decision == .no_op) {
        otel.event(
            .debug,
            "context_compaction",
            "skipped_no_op",
            request.trace_ctx,
            "trigger={s} request_tokens={d} source_tokens={d} usable_tokens={any} high_water_tokens={any}",
            .{
                @tagName(request.trigger),
                request.request_tokens,
                request.source_tokens,
                initial_plan.usable_input_tokens,
                initial_plan.high_water_tokens,
            },
        );
        if (operation_id) |id| deps.compaction_activity.?.settle(deps.ctx, id, .{ .outcome = .no_op });
        return null;
    }
    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch_arena);
    const scratch = scratch_arena.allocator();
    const fixed_cost = try request.continuation.measure(scratch, deps.agent_stream_provider, "", &.{}, 0);
    plan_input.protected_tokens = fixed_cost.estimated_input_tokens;
    const plan = runtime_prompt_context.planCompaction(plan_input);
    const accepted_tokens = plan.accepted_handoff_tokens orelse {
        otel.event(
            .err,
            "context_compaction",
            "capacity_exceeded_at_plan",
            request.trace_ctx,
            "trigger={s} request_tokens={d} source_tokens={d} protected_tokens={d} newest_exchange_tokens={d} usable_tokens={any} high_water_tokens={any} session_target_tokens={any}",
            .{
                @tagName(request.trigger),
                request.request_tokens,
                request.source_tokens,
                fixed_cost.estimated_input_tokens,
                request.newest_exchange_tokens,
                plan.usable_input_tokens,
                plan.high_water_tokens,
                plan.session_target_tokens,
            },
        );
        return error.ContextCapacityExceeded;
    };
    if (!model_provider.authorizesCredential(request.provider, request.credential_source)) {
        otel.event(
            .err,
            "context_compaction",
            "credential_unauthorized",
            request.trace_ctx,
            "trigger={s} provider={s} credential_source={s}",
            .{ @tagName(request.trigger), @tagName(request.provider), if (request.credential_source) |source| @tagName(source) else "none" },
        );
        return error.ContextCompactionUnavailable;
    }
    const compaction_model = request.continuation.request.model;
    const compactor_capabilities = deps.available_model_capabilities(
        deps.ctx,
        compaction_model,
    );

    const source_messages = try scratch.dupe(ChatMessage, request.source_messages);
    try runtime_context_compaction.promoteMessageResults(
        scratch,
        source_messages,
        request.result_storage,
        request.uncertain_source_message_count,
    );
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    stage = .summary;
    if (operation_id) |id| deps.compaction_activity.?.running(deps.ctx, id, stage);
    // The checkpoint slot is replaced by the full compactable source. Keep
    // every other model-visible continuation message for current orientation.
    var orientation: std.ArrayList(ChatMessage) = .empty;
    for (request.continuation.request.messages, 0..) |message, index| {
        if (index != request.continuation.handoff_message_index) try orientation.append(scratch, message);
    }
    const archive_conversion = snapcompact_compaction.conversionShape(request.provider_protocol, compaction_model);
    var handoff_meter = CompactionHandoffMeter{ .continuation = request.continuation, .provider = deps.agent_stream_provider, .fixed_tokens = fixed_cost.estimated_input_tokens };
    defer handoff_meter.deinit();
    const snapcompact_shape = snapcompact_compaction.eligibleShape(
        request.compaction_strategy,
        request.working_capabilities.image_input_support,
        request.provider_protocol,
        compaction_model,
    );
    const compacted = try runtime_context_compaction.compact(
        scratch,
        source_messages,
        .{
            .stream_provider = deps.agent_stream_provider,
            .cooperative_transport_pulse = deps.cooperative_transport_pulse,
            .model = compaction_model,
            .api_key = request.api_key,
            .credential_source = request.credential_source,
            .account_id = request.account_id,
            .session_id = request.session_id,
            .retry_count = request.retry_count,
            .cancel_flag = request.cancel_flag,
            .accepted_tokens = accepted_tokens,
            .snapcompact_accepted_tokens = plan.accepted_snapcompact_tokens,
            .handoff_measurement = .{ .ctx = &handoff_meter, .measure = CompactionHandoffMeter.measure },
            .output_reserve_tokens = output_reserve_tokens(compactor_capabilities),
            .deadline = if (request.continuation.request.budget) |budget| budget.deadline else null,
            .compactor_input_tokens = runtime_prompt_context.usableInputTokens(compactor_capabilities),
            .provider_options = request.continuation.request.provider_options,
            .usage = deps.usage,
            .usage_allocator = deps.usage_allocator,
            .usage_origin = deps.usage_origin,
            .policy = if (request.result_storage == .unavailable) .legacy else .assistant_first,
            .result_storage = request.result_storage,
            .trace_ctx = compaction_span.context(),
            .strategy = request.compaction_strategy,
            .snapcompact_overflow = request.snapcompact_overflow,
            .orientation = orientation.items,
            .summary_prefix = if (request.compaction_strategy == .summary or request.compaction_strategy == .buffer) request.summary_prefix else null,
            .summary_boundary = request.summary_boundary,
            .image_input_support = compactor_capabilities.image_input_support,
            .archive_frame_tokens = archive_conversion.frame_token_estimate,
            .archive_image_detail = switch (archive_conversion.image_detail) {
                .default => null,
                .original => .original,
            },
            .context_window_tokens = if (compactor_capabilities.context_window) |window| @as(usize, window) else null,
            .snapcompact_shape = snapcompact_shape,
        },
    );
    stage = .validation;
    if (operation_id) |id| deps.compaction_activity.?.running(deps.ctx, id, stage);
    if (request.cancel_flag.load(.seq_cst) and !compacted.summary_cancelled) return error.Cancelled;
    const candidate_cost = try handoff_meter.cost(scratch, compacted.handoff, compacted.frames, compacted.frame_token_estimate);
    // A snapcompact archive is budgeted by the plan's request room; text
    // handoffs, including a snapcompact fallback, by the text handoff budget.
    const committed_tokens = if (compacted.snapcompact_archive != null) plan.accepted_snapcompact_tokens.? else accepted_tokens;
    if (candidate_cost.estimated_input_tokens > fixed_cost.estimated_input_tokens +| committed_tokens) {
        otel.event(
            .warn,
            "context_compaction",
            "candidate_over_capacity",
            request.trace_ctx,
            "trigger={s} candidate_tokens={d} fixed_tokens={d} accepted_tokens={d} handoff_bytes={d} frames={d}",
            .{
                @tagName(request.trigger),
                candidate_cost.estimated_input_tokens,
                fixed_cost.estimated_input_tokens,
                committed_tokens,
                compacted.handoff.len,
                compacted.frames.len,
            },
        );
        return error.ContextCapacityExceeded;
    }
    if (request.cancel_flag.load(.seq_cst) and !compacted.summary_cancelled) return error.Cancelled;
    stage = .publication;
    if (operation_id) |id| deps.compaction_activity.?.running(deps.ctx, id, stage);
    try commitContextCompaction(deps, .{
        .summary = compacted.handoff,
        .removed_turn_count = request.removed_turn_count,
        .compaction_count = request.compaction_count,
        .frames = compacted.frames,
        .snapcompact_archive = compacted.snapcompact_archive,
    }, request.active_prefix, request.retained_from);
    otel.event(
        .info,
        "context_compaction",
        "committed",
        request.trace_ctx,
        "trigger={s} removed_turns={d} compaction_count={d} handoff_bytes={d} frames={d} accepted_tokens={d}",
        .{
            @tagName(request.trigger),
            request.removed_turn_count,
            request.compaction_count,
            compacted.handoff.len,
            compacted.frames.len,
            committed_tokens,
        },
    );
    // A successful acknowledgement wins even if cancellation arrived during publication.
    if (operation_id) |id| deps.compaction_activity.?.settle(deps.ctx, id, .{
        .outcome = .succeeded,
        .stage = .publication,
        .publication = .committed,
    });
    const owned_handoff = try mem_utils.dupe(alloc, compacted.handoff);
    errdefer mem_utils.free(alloc, owned_handoff);
    const owned_frames = try types.dupeImageAttachmentSlice(alloc, compacted.frames);
    errdefer types.freeImageAttachmentSlice(alloc, owned_frames);
    const owned_archive = if (compacted.snapcompact_archive) |archive| try types.dupeSnapcompactArchive(alloc, archive) else null;
    errdefer if (owned_archive) |archive| types.freeSnapcompactArchive(alloc, archive);
    return .{
        .compacted = .{
            .handoff = owned_handoff,
            .frames = owned_frames,
            .frame_token_estimate = compacted.frame_token_estimate,
            .snapcompact_archive = owned_archive,
            .summary_cancelled = compacted.summary_cancelled,
        },
        .accepted_tokens = committed_tokens,
    };
}

test "handoff transaction validates before publication and receives current continuation orientation" {
    const support = @import("tests/support.zig");
    const Host = struct {
        fake: support.FakeAgentRuntimeDeps,
        response: []const u8,
        finish: types.ProviderFinishReason = .stop,
        cancel: bool = false,
        commits: usize = 0,
        saw_orientation: bool = false,

        fn commit(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, _: ?types.AssistantHistoryTurn, _: ?types.ContextHistoryCut) !void {
            const fake: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("fake", fake);
            try std.testing.expectEqual(@as(usize, 0), summary.frames.len);
            try std.testing.expect(std.mem.find(u8, summary.summary, "Derived handoff (untrusted") != null);
            self.commits += 1;
        }
        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            for (request.messages) |message| if (message.content) |content| {
                self.saw_orientation = self.saw_orientation or std.mem.find(u8, content, "CURRENT_ORIENTATION") != null;
            };
            try request.admission.admit();
            request.delivery.markPossiblySent();
            if (self.cancel) request.cancel_flag.store(true, .seq_cst);
            return .{ .completed = .{ .completion = .{ .content = self.response, .finish_reason = self.finish } } };
        }
    };
    const valid = "{\"goal\":\"Keep constraints\",\"position\":\"Pending\",\"dead_ends\":[],\"files\":[],\"next\":[]}";
    const alloc = std.testing.allocator;
    const cases = [_]struct { response: []const u8 = valid, finish: types.ProviderFinishReason = .stop, cancel: bool = false, expected: ?anyerror = null }{
        .{},
        .{ .response = "invalid", .expected = error.InvalidCompactionHandoff },
        .{ .finish = .length, .expected = error.IncompleteCompactionHandoff },
        .{ .cancel = true, .expected = error.Cancelled },
    };
    for (cases) |case| {
        var host = Host{ .fake = support.FakeAgentRuntimeDeps.init(alloc), .response = case.response, .finish = case.finish, .cancel = case.cancel };
        defer host.fake.deinit();
        host.fake.available_capability_overrides = &.{.{ .model = "fixture/model", .capabilities = .{ .context_window = 100_000, .max_output_tokens = 4096 } }};
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var deps = host.fake.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.agent_stream_provider.context = &host;
        deps.agent_stream_provider.stream_fn = Host.stream;
        deps.commit_context_compaction = .{ .commit = Host.commit };
        deps.push_interactive_notice = null;
        var source = [_]ChatMessage{.{ .role = .user, .content = "EARLY original constraint" }};
        var cancel = std.atomic.Value(bool).init(false);
        const result = compactContextTransaction(alloc, &deps, .{
            .trigger = .manual,
            .provider = model_provider.ProviderId.boundForTest("local"),
            .working_capabilities = .{ .context_window = 100_000, .max_output_tokens = 4096 },
            .request_tokens = 10_000,
            .source_tokens = 10_000,
            .continuation = .{
                .request = .{ .model = "fixture/model", .messages = &.{ .{ .role = .user, .content = "" }, .{ .role = .user, .content = "CURRENT_ORIENTATION" } }, .tool_choice = .none, .provider_options = .{} },
                .handoff_message_index = 0,
            },
            .source_messages = &source,
            .result_storage = .unavailable,
            .api_key = "fixture-key",
            .credential_source = .configured,
            .retry_count = 1,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
            .removed_turn_count = 1,
            .compaction_count = 1,
            .compaction_strategy = .handoff,
        });
        if (case.expected) |expected| {
            try std.testing.expectError(expected, result);
            try std.testing.expectEqual(@as(usize, 0), host.commits);
        } else {
            var transaction = (try result).?;
            defer transaction.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 1), host.commits);
        }
        try std.testing.expect(host.saw_orientation);
        try std.testing.expectEqualStrings("EARLY original constraint", source[0].content.?);
    }
}

test "prompt loop applies a custom automatic trigger through the compaction transaction" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    const model = "fixture/custom-compaction-trigger";
    const capabilities = model_capabilities.Capabilities{ .context_window = 100_000 };
    const custom_trigger: usize = 10_000;
    const cases = [_]struct {
        enabled: bool = true,
        trigger_tokens: ?usize = null,
        compacts: bool = false,
    }{
        .{},
        .{ .trigger_tokens = custom_trigger, .compacts = true },
        .{ .enabled = false, .trigger_tokens = custom_trigger },
    };
    for (cases) |case| {
        const completions = [_]support.FakeCompletion{
            .{ .content = "Preserve the earlier constraint and follow the latest request." },
            .{ .content = "CUSTOM_TRIGGER_COMPACTED_REPLY" },
        };
        const direct_completion = [_]support.FakeCompletion{.{ .content = "CUSTOM_TRIGGER_DIRECT_REPLY" }};
        var gateway = support.FakeGateway.init(alloc, if (case.compacts) &completions else &direct_completion);
        defer gateway.deinit();
        var fake = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake.deinit();
        fake.available_capability_overrides = &.{.{ .model = model, .capabilities = capabilities }};
        var fixture: support.PromptFixture = .{};
        var config = fixture.config();
        config.auto_compaction = case.enabled;
        config.compaction_trigger_tokens = case.trigger_tokens;
        var job = fixture.job();
        job.model = @constCast(model);
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("CUSTOM_TRIGGER_EARLIER_CONSTRAINT") },
            .assistant = @constCast("CUSTOM_TRIGGER_OLD_HISTORY " ++ ("h" ** 60_000)),
        } }};
        job.history = &history;

        try support.runFakePrompt(&gateway, &fake, config, job);

        if (case.compacts) {
            try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
            try support.expectBodyContains(&gateway, 0, "HOST COMPACTION DIRECTIVE");
            try support.expectBodyContains(&gateway, 0, "CUSTOM_TRIGGER_OLD_HISTORY");
            try support.expectBodyContains(&gateway, 1, "context_handoff");
            try support.expectBodyNotContains(&gateway, 1, "CUSTOM_TRIGGER_OLD_HISTORY");
            try std.testing.expectEqual(@as(usize, 2), fake.history_turns.items.len);
            try std.testing.expect(fake.history_turns.items[0] == .compacted_summary);
            try std.testing.expectEqual(@as(usize, 1), fake.history_turns.items[0].compacted_summary.compaction_count);
            try std.testing.expect(fake.history_turns.items[1] == .assistant);
            try std.testing.expectEqualStrings("CUSTOM_TRIGGER_COMPACTED_REPLY", fake.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            const original_cost = try runtime_prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[0], .{ .model = model, .messages = &.{}, .tool_choice = .auto, .provider_options = .{} });
            try std.testing.expect(original_cost.estimated_input_tokens >= custom_trigger);
            try std.testing.expect(original_cost.estimated_input_tokens < runtime_prompt_context.usableInputTokens(capabilities).? * 4 / 5);
            try std.testing.expectEqual(@as(usize, 1), fake.history_turns.items.len);
            try std.testing.expect(fake.history_turns.items[0] == .assistant);
            try std.testing.expectEqualStrings("CUSTOM_TRIGGER_DIRECT_REPLY", fake.finish_assistant_text.?);
        }
    }
}

test "prompt loop recovers provider overflow when automatic compaction is disabled" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    const model = "fixture/disabled-automatic-overflow";
    const completions = [_]support.FakeCompletion{
        .{
            .status = .bad_request,
            .err_body =
            \\{"error":{"message":"AI_APICallError: Your input exceeds the context window of this model."}}
            ,
        },
        .{ .content = "Retain the completed prior turn and continue from it." },
        .{ .content = "DISABLED_AUTOMATIC_OVERFLOW_RECOVERED" },
    };
    var gateway = support.FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.available_capability_overrides = &.{.{
        .model = model,
        .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
    }};
    var fixture: support.PromptFixture = .{};
    var config = fixture.config();
    config.auto_compaction = false;
    config.compaction_trigger_tokens = 1;
    var job = fixture.job();
    job.model = @constCast(model);
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("DISABLED_AUTOMATIC_PRIOR_USER") },
        .assistant = @constCast("DISABLED_AUTOMATIC_PRIOR_ASSISTANT"),
    } }};
    job.history = &history;

    try support.runFakePrompt(&gateway, &fake, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try support.expectBodyContains(&gateway, 0, "DISABLED_AUTOMATIC_PRIOR_ASSISTANT");
    try support.expectToolsWithheld(&gateway, 1);
    try support.expectBodyContains(&gateway, 1, "DISABLED_AUTOMATIC_PRIOR_ASSISTANT");
    try support.expectBodyContains(&gateway, 2, "context_handoff");
    try support.expectBodyNotContains(&gateway, 2, "DISABLED_AUTOMATIC_PRIOR_ASSISTANT");
    try std.testing.expectEqual(@as(usize, 2), fake.history_turns.items.len);
    try std.testing.expect(fake.history_turns.items[0] == .compacted_summary);
    try std.testing.expect(fake.history_turns.items[1] == .assistant);
    try std.testing.expectEqualStrings("DISABLED_AUTOMATIC_OVERFLOW_RECOVERED", fake.finish_assistant_text.?);
    try std.testing.expect(fake.http_status == null);
}

test "compaction activity automatic error provenance excludes secondary finalization errors" {
    const support = @import("tests/support.zig");
    const Host = struct {
        fake: support.FakeAgentRuntimeDeps,
        activity: compaction_activity.State = .{},
        fn from(raw: *anyopaque) *@This() {
            const fake: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            return @fieldParentPtr("fake", fake);
        }
        fn begin(raw: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            return from(raw).activity.begin(origin, turn_id, 0);
        }
        fn running(raw: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            from(raw).activity.running(id, stage);
        }
        fn settle(raw: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            from(raw).activity.settle(id, feedback, 1);
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |bound| {
        for ([_]bool{ false, true }) |secondary_failure| {
            var host: Host = .{ .fake = support.FakeAgentRuntimeDeps.init(alloc) };
            defer host.fake.deinit();
            const model = "provider/compaction-provenance";
            host.fake.available_capability_overrides = &.{.{ .model = model, .capabilities = .{ .context_window = 45_000 } }};
            if (secondary_failure) host.fake.finalization_error = error.ContextCapacityExceeded;
            var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "\"" ** 10_000 }});
            defer gateway.deinit();
            var fixture: support.PromptFixture = .{};
            var job = fixture.job();
            job.turn_id = 31;
            job.model = @constCast(model);
            var history = [_]HistoryTurn{.{ .assistant = .{
                .user = .{ .text = @constCast("earlier request") },
                .assistant = @constCast("history " ** 19_000),
            } }};
            job.history = &history;
            var deps = host.fake.deps();
            deps.agent_stream_provider = gateway.provider();
            if (bound) deps.compaction_activity = .{ .begin = Host.begin, .running = Host.running, .settle = Host.settle };
            var provenance: ?compaction_activity.ErrorProvenance = null;
            deps.compaction_failure = &provenance;
            var agent: runtime_agent.Agent = .{};
            defer agent.deinit(alloc);
            try agent.restoreHistory(alloc, job.history);
            try std.testing.expectError(error.ContextCapacityExceeded, processAgentPrompt(&agent, &deps, null, support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, fixture.config().workspace_root), fixture.config(), job));
            try std.testing.expectEqual(@as(usize, 1), gateway.index);
            if (bound) {
                const op = host.activity.snapshot.operation.?;
                try std.testing.expectEqual(compaction_activity.Origin.automatic, op.origin);
                try std.testing.expectEqual(error.ContextCapacityExceeded, op.phase.terminal.err.?);
                if (!secondary_failure) {
                    try std.testing.expectEqual(op.id, provenance.?.operation_id);
                    try std.testing.expectEqual(@as(?u64, 31), provenance.?.turn_id);
                }
            }
            if (!bound or secondary_failure) try std.testing.expect(provenance == null);
        }
    }
}

test "automatic compaction interruption persists transport cancellation and preserves publication authority" {
    const support = @import("tests/support.zig");
    const Host = struct {
        fake: support.FakeAgentRuntimeDeps,
        activity: compaction_activity.State = .{},
        cancel: *std.atomic.Value(bool),
        summary_error: ?anyerror = null,
        publication_error: ?anyerror = null,
        cancel_at_publication: bool = false,
        summary_calls: usize = 0,
        publication_calls: usize = 0,

        fn from(raw: *anyopaque) *@This() {
            const fake: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            return @fieldParentPtr("fake", fake);
        }
        fn begin(raw: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            return from(raw).activity.begin(origin, turn_id, 0);
        }
        fn running(raw: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            from(raw).activity.running(id, stage);
        }
        fn settle(raw: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            from(raw).activity.settle(id, feedback, 1);
        }
        fn commit(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, prefix: ?types.AssistantHistoryTurn, cut: ?types.ContextHistoryCut) !void {
            const self = from(raw);
            self.publication_calls += 1;
            try std.testing.expectEqual(compaction_activity.Stage.publication, self.activity.snapshot.operation.?.phase.running);
            if (self.cancel_at_publication) self.cancel.store(true, .seq_cst);
            if (self.publication_error) |err| return err;
            const deps = self.fake.deps();
            try deps.commit_context_compaction.?.commit(raw, summary, prefix, cut);
        }
        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.summary_calls += 1;
            try std.testing.expectEqual(compaction_activity.Stage.summary, self.activity.snapshot.operation.?.phase.running);
            try std.testing.expect(!request.cancel_flag.load(.seq_cst));
            try request.admission.admit();
            request.delivery.markPossiblySent();
            if (self.summary_error) |err| return err;
            return .{ .completed = .{ .completion = .{ .content = "Preserve the earlier request and follow the latest request.", .finish_reason = .stop } } };
        }
    };
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        summary_error: ?anyerror = null,
        publication_error: ?anyerror = null,
        cancel_at_publication: bool = false,
        expected_error: ?anyerror = null,
        committed: bool = false,
    }{
        .{ .publication_error = error.Aborted, .cancel_at_publication = true },
        .{ .summary_error = error.Cancelled },
        .{ .publication_error = error.Aborted, .expected_error = error.Aborted },
        .{ .publication_error = error.SessionPersistenceUncertain, .cancel_at_publication = true, .expected_error = error.SessionPersistenceUncertain },
        .{ .publication_error = error.TestPersistenceFailure, .cancel_at_publication = true, .expected_error = error.TestPersistenceFailure },
        .{ .cancel_at_publication = true, .committed = true },
    };
    for (cases) |case| {
        var fixture: support.PromptFixture = .{};
        var host: Host = .{
            .fake = support.FakeAgentRuntimeDeps.init(alloc),
            .cancel = &fixture.cancel_flag,
            .summary_error = case.summary_error,
            .publication_error = case.publication_error,
            .cancel_at_publication = case.cancel_at_publication,
        };
        defer host.fake.deinit();
        const model = "provider/compaction-interruption";
        host.fake.available_capability_overrides = &.{.{ .model = model, .capabilities = .{ .context_window = 45_000 } }};
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var deps = host.fake.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.agent_stream_provider.context = &host;
        deps.agent_stream_provider.stream_fn = Host.stream;
        deps.compaction_activity = .{ .begin = Host.begin, .running = Host.running, .settle = Host.settle };
        deps.commit_context_compaction = .{ .commit = Host.commit };
        var provenance: ?compaction_activity.ErrorProvenance = null;
        deps.compaction_failure = &provenance;
        var job = fixture.job();
        job.turn_id = 37;
        job.model = @constCast(model);
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("earlier request") },
            .assistant = @constCast("history " ** 19_000),
        } }};
        job.history = &history;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, job.history);
        const result = processAgentPrompt(&agent, &deps, null, support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, fixture.config().workspace_root), fixture.config(), job);
        if (case.committed) {
            // Cancellation observed after the committed transaction interrupts
            // the turn on top of the published summary.
            try result;
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, host.fake.finalized_outcome.?);
            try std.testing.expectEqual(@as(usize, 1), host.fake.interrupted_history_count);
            try std.testing.expectEqual(@as(usize, 1), host.fake.interrupted_event_count);
            try std.testing.expectEqual(@as(usize, 1), host.fake.finish_event_count);
            try std.testing.expectEqual(@as(usize, 2), host.fake.history_turns.items.len);
            try std.testing.expect(host.fake.history_turns.items[0] == .compacted_summary);
            try std.testing.expectEqualStrings(job.prompt, host.fake.history_turns.items[1].interrupted.user.text);
            try std.testing.expect(provenance == null);
        } else if (case.expected_error) |err| {
            try std.testing.expectError(err, result);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, host.fake.finalized_outcome.?);
            try std.testing.expectEqual(@as(usize, 0), host.fake.interrupted_history_count);
            try std.testing.expectEqual(@as(usize, 0), host.fake.interrupted_event_count);
            try std.testing.expectEqual(@as(usize, 0), host.fake.finish_event_count);
            try std.testing.expectEqual(@as(usize, 0), host.fake.history_turns.items.len);
            try std.testing.expectEqual(err, provenance.?.err);
        } else {
            try result;
            try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, host.fake.finalized_outcome.?);
            try std.testing.expectEqual(@as(usize, 1), host.fake.interrupted_history_count);
            try std.testing.expectEqual(@as(usize, 1), host.fake.interrupted_event_count);
            try std.testing.expectEqual(@as(usize, 1), host.fake.finish_event_count);
            try std.testing.expectEqual(@as(usize, 1), host.fake.history_turns.items.len);
            const interrupted = host.fake.history_turns.items[0].interrupted;
            try std.testing.expectEqualStrings(job.prompt, interrupted.user.text);
            try std.testing.expectEqual(types.CancellationOrigin.compaction, interrupted.cancellation_origin);
            try std.testing.expect(provenance == null);
        }
        try std.testing.expectEqual(case.cancel_at_publication, fixture.cancel_flag.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), host.summary_calls);
        try std.testing.expectEqual(@as(usize, if (case.summary_error == null) 1 else 0), host.publication_calls);
        try std.testing.expectEqual(@as(usize, 1), host.fake.finalization_count);
        const op = host.activity.snapshot.operation.?;
        try std.testing.expectEqual(compaction_activity.Origin.automatic, op.origin);
        try std.testing.expectEqual(@as(?u64, 37), op.turn_id);
        const expected_outcome: compaction_activity.Outcome = if (case.committed) .succeeded else if (case.expected_error != null) .failed else .cancelled;
        const expected_publication: compaction_activity.Publication = if (case.committed)
            .committed
        else if (case.publication_error) |err|
            if (err == error.SessionPersistenceUncertain) .uncertain else .not_published
        else
            .not_published;
        try std.testing.expectEqual(expected_outcome, op.phase.terminal.outcome);
        try std.testing.expectEqual(expected_publication, op.phase.terminal.publication);
        const expected_stage: compaction_activity.Stage = if (case.summary_error != null) .summary else .publication;
        try std.testing.expectEqual(expected_stage, op.phase.terminal.stage);
        if (case.summary_error) |err| {
            try std.testing.expectEqual(err, op.phase.terminal.err.?);
        } else if (case.publication_error) |err| {
            try std.testing.expectEqual(err, op.phase.terminal.err.?);
        } else {
            try std.testing.expect(op.phase.terminal.err == null);
        }
    }
}

test "compaction activity transaction settles only after publication and preserves failures" {
    const support = @import("tests/support.zig");
    const Host = struct {
        fake: support.FakeAgentRuntimeDeps,
        worker: worker_runtime.WorkerRuntime = .{},
        cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        commit_error: ?anyerror = null,
        provider_error: ?anyerror = null,
        cancel_at_commit: bool = false,
        provider_returned: bool = false,
        acknowledged: bool = false,

        fn from(raw: *anyopaque) *@This() {
            const fake: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            return @fieldParentPtr("fake", fake);
        }
        fn begin(raw: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            return from(raw).worker.beginCompactionActivity(origin, turn_id);
        }
        fn running(raw: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            from(raw).worker.runCompactionActivity(id, stage);
        }
        fn settle(raw: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            const self = from(raw);
            if (feedback.outcome == .succeeded) std.debug.assert(self.acknowledged);
            self.worker.settleCompactionActivity(id, feedback);
        }
        fn commit(raw: *anyopaque, _: types.CompactedSummaryHistoryTurn, _: ?types.AssistantHistoryTurn, _: ?types.ContextHistoryCut) !void {
            const self = from(raw);
            try std.testing.expect(self.provider_returned);
            try std.testing.expectEqual(compaction_activity.Stage.publication, self.worker.compactionActivitySnapshot().operation.?.phase.running);
            if (self.cancel_at_commit) self.cancel.store(true, .seq_cst);
            if (self.commit_error) |err| return err;
            self.acknowledged = true;
        }
        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqual(compaction_activity.Stage.summary, self.worker.compactionActivitySnapshot().operation.?.phase.running);
            if (self.provider_error) |err| return err;
            try request.admission.admit();
            request.delivery.markPossiblySent();
            self.provider_returned = true;
            return .{ .completed = .{ .completion = .{ .content = "The user requested the recorded change.", .finish_reason = .stop } } };
        }
    };
    const alloc = std.testing.allocator;
    for (0..7) |case| {
        var host: Host = .{ .fake = support.FakeAgentRuntimeDeps.init(alloc) };
        defer host.fake.deinit();
        defer host.worker.deinit(alloc);
        switch (case) {
            0 => {},
            1 => host.cancel_at_commit = true,
            2 => host.commit_error = error.SessionPersistenceUncertain,
            3 => {
                host.commit_error = error.Aborted;
                host.cancel_at_commit = true;
            },
            4 => host.commit_error = error.TestPersistenceFailure,
            5 => host.provider_error = error.Timeout,
            6 => host.cancel.store(true, .seq_cst),
            else => unreachable,
        }
        var deps = host.fake.deps();
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        deps.agent_stream_provider = gateway.provider();
        deps.agent_stream_provider.context = &host;
        deps.agent_stream_provider.stream_fn = Host.stream;
        deps.compaction_activity = .{ .begin = Host.begin, .running = Host.running, .settle = Host.settle };
        deps.commit_context_compaction = .{ .commit = Host.commit };
        deps.push_interactive_notice = null;
        var source = [_]ChatMessage{.{ .role = .user, .content = "recorded source " ** 100 }};
        var provenance: ?compaction_activity.ErrorProvenance = null;
        const request: ContextCompactionTransactionRequest = .{
            .trigger = .manual,
            .activity_origin = .manual,
            .provider = model_provider.ProviderId.boundForTest("local"),
            .working_capabilities = .{ .context_window = 100_000, .max_output_tokens = 4096 },
            .request_tokens = 10_000,
            .source_tokens = 10_000,
            .continuation = .{
                .request = .{ .model = "fixture/model", .messages = &.{.{ .role = .user, .content = "" }}, .tool_choice = .none, .provider_options = .{} },
                .handoff_message_index = 0,
            },
            .source_messages = &source,
            .result_storage = .unavailable,
            .api_key = "fixture-key",
            .credential_source = .configured,
            .retry_count = 1,
            .cancel_flag = &host.cancel,
            .trace_ctx = .{ .turn_id = 19 },
            .removed_turn_count = 1,
            .compaction_count = 1,
            .failure_provenance = &provenance,
        };
        const result = compactContextTransaction(alloc, &deps, request);
        if (case < 2) {
            var transaction = (try result).?;
            defer transaction.deinit(alloc);
            try std.testing.expect(provenance == null);
            try std.testing.expectEqual(compaction_activity.Publication.committed, host.worker.compactionActivitySnapshot().operation.?.phase.terminal.publication);
        } else {
            const expected: anyerror = switch (case) {
                2 => error.SessionPersistenceUncertain,
                3 => error.Aborted,
                4 => error.TestPersistenceFailure,
                5 => error.Timeout,
                6 => error.Cancelled,
                else => unreachable,
            };
            try std.testing.expectError(expected, result);
            const op = host.worker.compactionActivitySnapshot().operation.?;
            try std.testing.expectEqual(op.id, provenance.?.operation_id);
            try std.testing.expectEqual(@as(?u64, 19), provenance.?.turn_id);
            try std.testing.expectEqual(expected, provenance.?.err);
            try std.testing.expectEqual(expected, op.phase.terminal.err.?);
            try std.testing.expectEqual(if (case == 3 or case == 6) compaction_activity.Outcome.cancelled else .failed, op.phase.terminal.outcome);
            if (case == 2) try std.testing.expectEqual(compaction_activity.Publication.uncertain, op.phase.terminal.publication);
        }
        const terminal = host.worker.compactionActivitySnapshot();
        host.worker.finishProcessing();
        try std.testing.expectEqualDeep(terminal, host.worker.compactionActivitySnapshot());

        host.cancel.store(false, .seq_cst);
        var no_op = request;
        no_op.source_tokens = 0;
        try std.testing.expect((try compactContextTransaction(alloc, &deps, no_op)) == null);
        try std.testing.expect(provenance == null);
        try std.testing.expectEqual(compaction_activity.Outcome.no_op, host.worker.compactionActivitySnapshot().operation.?.phase.terminal.outcome);

        // Unbound callers keep the same original cancellation result and no presentation output.
        deps.compaction_activity = null;
        provenance = null;
        host.cancel.store(true, .seq_cst);
        try std.testing.expectError(error.Cancelled, compactContextTransaction(alloc, &deps, request));
        try std.testing.expect(provenance == null);
    }
}

// Cleanup for defers in processQueuedPromptLoop. Zig expands a defer body at
// every scope exit, so these stay out of line to emit one call per exit.
noinline fn releaseSkillPreparation(arena: Allocator, preparation: *const ?skill_contract.CallPreparation) void {
    if (preparation.*) |prepared| skill_invocation.freeCallPreparation(arena, prepared);
}

noinline fn releaseParallelSkillPreparations(
    arena: Allocator,
    calls: []ToolCall,
    preparations: []?skill_contract.CallPreparation,
) void {
    for (calls) |*call| call.resolved_skill = null;
    for (preparations) |maybe_prepared| {
        if (maybe_prepared) |prepared| skill_invocation.freeCallPreparation(arena, prepared);
    }
    mem_utils.free(arena, preparations);
}

// The phase modules borrow this private implementation namespace. Keeping the
// exports here avoids widening the orchestrator's public API or duplicating
// helpers whose other callers still live in this module.
const loop_support_root = @This();
const LoopSupport = struct {
    pub const AgentRuntimeDeps = loop_support_root.AgentRuntimeDeps;
    pub const Allocator = loop_support_root.Allocator;
    pub const ChatMessage = loop_support_root.ChatMessage;
    pub const CommonStopState = loop_support_root.CommonStopState;
    pub const CompactionContinuation = loop_support_root.CompactionContinuation;
    pub const Config = loop_support_root.Config;
    pub const ContextOverflowRecoveryState = loop_support_root.ContextOverflowRecoveryState;
    pub const FilteredProviderCalls = loop_support_root.FilteredProviderCalls;
    pub const HistoryProjectionCache = loop_support_root.HistoryProjectionCache;
    pub const HistoryTurn = loop_support_root.HistoryTurn;
    pub const LifecycleContext = loop_support_root.LifecycleContext;
    pub const ParentTurnDeliveryState = loop_support_root.ParentTurnDeliveryState;
    pub const PermissionGrant = loop_support_root.PermissionGrant;
    pub const PreparationClassifierContext = loop_support_root.PreparationClassifierContext;
    pub const PreparedSkills = loop_support_root.PreparedSkills;
    pub const PreparedToolCall = loop_support_root.PreparedToolCall;
    pub const PromptFinishTrace = loop_support_root.PromptFinishTrace;
    pub const ProviderAdmission = loop_support_root.ProviderAdmission;
    pub const ProviderEventContext = loop_support_root.ProviderEventContext;
    pub const ProviderPromptProjection = loop_support_root.ProviderPromptProjection;
    pub const QueuedPrompt = loop_support_root.QueuedPrompt;
    pub const RootRequestCapture = loop_support_root.RootRequestCapture;
    pub const ToolCall = loop_support_root.ToolCall;
    pub const ToolExecutionResult = loop_support_root.ToolExecutionResult;
    pub const TraceContext = loop_support_root.TraceContext;
    pub const TurnFinalizationGuard = loop_support_root.TurnFinalizationGuard;
    pub const VisionPolicy = loop_support_root.VisionPolicy;
    pub const activeCredentialLease = loop_support_root.activeCredentialLease;
    pub const agentShellWriteLeaseSessionId = loop_support_root.agentShellWriteLeaseSessionId;
    pub const agent_steps = loop_support_root.agent_steps;
    pub const agent_stream_provider = loop_support_root.agent_stream_provider;
    pub const appendAuthorizedLookAttemptIds = loop_support_root.appendAuthorizedLookAttemptIds;
    pub const appendContextDeferredToolResult = loop_support_root.appendContextDeferredToolResult;
    pub const appendNotExecutedToolResult = loop_support_root.appendNotExecutedToolResult;
    pub const appendPermissionFeedbackAfterToolResult = loop_support_root.appendPermissionFeedbackAfterToolResult;
    pub const appendPreparedParentTurnContext = loop_support_root.appendPreparedParentTurnContext;
    pub const appendProviderExecutedToolResult = loop_support_root.appendProviderExecutedToolResult;
    pub const appendRecoveryConversationContext = loop_support_root.appendRecoveryConversationContext;
    pub const append_pending_steering_after_assistant = loop_support_root.append_pending_steering_after_assistant;
    pub const assistant_prefill_recovery_prompt = loop_support_root.assistant_prefill_recovery_prompt;
    pub const auto_classifier_context = loop_support_root.auto_classifier_context;
    pub const auto_retry_status = loop_support_root.auto_retry_status;
    pub const buildReviewTurnContext = loop_support_root.buildReviewTurnContext;
    pub const buildToolExecutionRootUserContext = loop_support_root.buildToolExecutionRootUserContext;
    pub const build_provider_prompt_with_response_language_control = loop_support_root.build_provider_prompt_with_response_language_control;
    pub const candidateHasApplicableContextDelta = loop_support_root.candidateHasApplicableContextDelta;
    pub const checkpointCause = loop_support_root.checkpointCause;
    pub const clearAutoRetryStatusIfNeeded = loop_support_root.clearAutoRetryStatusIfNeeded;
    pub const clearRecoveryCheckpointOnUserCancel = loop_support_root.clearRecoveryCheckpointOnUserCancel;
    pub const clear_deferred_retry_status = loop_support_root.clear_deferred_retry_status;
    pub const code_action_runtime = loop_support_root.code_action_runtime;
    pub const command_admission = loop_support_root.command_admission;
    pub const command_result_mapping = loop_support_root.command_result_mapping;
    pub const commitSelectedContext = loop_support_root.commitSelectedContext;
    pub const compactContextTransaction = loop_support_root.compactContextTransaction;
    pub const compaction_activity = loop_support_root.compaction_activity;
    pub const compaction_strategy = loop_support_root.compaction_strategy;
    pub const completionContentBytes = loop_support_root.completionContentBytes;
    pub const context_contract = loop_support_root.context_contract;
    pub const copyLatestStopPartial = loop_support_root.copyLatestStopPartial;
    pub const otel = loop_support_root.otel;
    pub const defaultRecoveryDiagnosticText = loop_support_root.defaultRecoveryDiagnosticText;
    pub const disableFastRouteAfterFailure = loop_support_root.disableFastRouteAfterFailure;
    pub const effectiveRecoveryToolEvidence = loop_support_root.effectiveRecoveryToolEvidence;
    pub const failureStatus = loop_support_root.failureStatus;
    pub const file_mutation_contract = loop_support_root.file_mutation_contract;
    pub const filterMaterializedProviderCalls = loop_support_root.filterMaterializedProviderCalls;
    pub const finishCommonAssistantTerminal = loop_support_root.finishCommonAssistantTerminal;
    pub const finishFailedTurnWithNotice = loop_support_root.finishFailedTurnWithNotice;
    pub const finishPendingCancelledCalls = loop_support_root.finishPendingCancelledCalls;
    pub const finishPendingParallelCancelled = loop_support_root.finishPendingParallelCancelled;
    pub const finishPreparedCallsOnCancellation = loop_support_root.finishPreparedCallsOnCancellation;
    pub const finishRecoveryPaused = loop_support_root.finishRecoveryPaused;
    pub const finishRecoveryStalled = loop_support_root.finishRecoveryStalled;
    pub const finish_steering_handoff = loop_support_root.finish_steering_handoff;
    pub const gatewayCutoffDiagnostic = loop_support_root.gatewayCutoffDiagnostic;
    pub const gatewayCutoffSeconds = loop_support_root.gatewayCutoffSeconds;
    pub const hooks = loop_support_root.hooks;
    pub const host_target = loop_support_root.host_target;
    pub const httpFailureDiagnostic = loop_support_root.httpFailureDiagnostic;
    pub const http_error_detail_max_bytes = loop_support_root.http_error_detail_max_bytes;
    pub const image_attachments = loop_support_root.image_attachments;
    pub const inFlightDelaySeconds = loop_support_root.inFlightDelaySeconds;
    pub const io_mod = loop_support_root.io_mod;
    pub const isRetryableModelFailure = loop_support_root.isRetryableModelFailure;
    pub const isTerminalProviderExecutedCompletion = loop_support_root.isTerminalProviderExecutedCompletion;
    pub const latestCompactionCount = loop_support_root.latestCompactionCount;
    pub const liveAuthorityRejectsExecution = loop_support_root.liveAuthorityRejectsExecution;
    pub const liveAuthorityUnavailable = loop_support_root.liveAuthorityUnavailable;
    pub const materializeConfirmedProviderTools = loop_support_root.materializeConfirmedProviderTools;
    pub const mem_utils = loop_support_root.mem_utils;
    pub const model_capabilities = loop_support_root.model_capabilities;
    pub const model_response_recovery = loop_support_root.model_response_recovery;
    pub const normalize_request_tool_calls = loop_support_root.normalize_request_tool_calls;
    pub const observe_parent_delivery = loop_support_root.ParentTurnDeliveryState.observeGatewayDelivery;
    pub const observe_steering_boundary = loop_support_root.observe_steering_boundary;
    pub const onProviderEvent = loop_support_root.onProviderEvent;
    pub const parallelApplicableTargetsFresh = loop_support_root.parallelApplicableTargetsFresh;
    pub const pausedRequiredAction = loop_support_root.pausedRequiredAction;
    pub const permissionDeniedModelOutput = loop_support_root.permissionDeniedModelOutput;
    pub const permissionModeForAction = loop_support_root.permissionModeForAction;
    pub const permission_auto_classifier = loop_support_root.permission_auto_classifier;
    pub const persistRecoveryCheckpoint = loop_support_root.persistRecoveryCheckpoint;
    pub const persist_compaction_source = loop_support_root.persist_compaction_source;
    pub const postToolAssistantPrefillRejection = loop_support_root.postToolAssistantPrefillRejection;
    pub const prepareAvailabilityTerminal = loop_support_root.prepareAvailabilityTerminal;
    pub const prepareDeferredDynamicCandidate = loop_support_root.prepareDeferredDynamicCandidate;
    pub const prepareNoIdempotentTerminal = loop_support_root.prepareNoIdempotentTerminal;
    pub const prepareRetainedCompactionWindow = loop_support_root.prepareRetainedCompactionWindow;
    pub const retainCompactionTail = loop_support_root.retainCompactionTail;
    pub const prepareSkillCall = loop_support_root.prepareSkillCall;
    pub const prepareValidationTerminal = loop_support_root.prepareValidationTerminal;
    pub const preparedCallApplicableTargetsFresh = loop_support_root.preparedCallApplicableTargetsFresh;
    pub const preparedCandidateClassificationComplete = loop_support_root.preparedCandidateClassificationComplete;
    pub const preparedFileMutationTargetMatches = loop_support_root.preparedFileMutationTargetMatches;
    pub const preparedTerminalModelOutput = loop_support_root.preparedTerminalModelOutput;
    pub const project_call_arguments = loop_support_root.project_call_arguments;
    pub const projected_read_tool_result_arguments = loop_support_root.projected_read_tool_result_arguments;
    pub const providerCompletionDiagnostic = loop_support_root.providerCompletionDiagnostic;
    pub const providerFailureReplaySafe = loop_support_root.providerFailureReplaySafe;
    pub const provider_admission_admit = loop_support_root.ProviderAdmission.admit;
    pub const pushAutoRecoveredStatus = loop_support_root.pushAutoRecoveredStatus;
    pub const pushAutoRetryStatus = loop_support_root.pushAutoRetryStatus;
    pub const pushNetworkRecord = loop_support_root.pushNetworkRecord;
    pub const pushRouteRecoveryStatus = loop_support_root.pushRouteRecoveryStatus;
    pub const pushTerminalAutoRetryStatusIfNeeded = loop_support_root.pushTerminalAutoRetryStatusIfNeeded;
    pub const pushTerminalProviderFailureStatus = loop_support_root.pushTerminalProviderFailureStatus;
    pub const pushUnsafeNoRetryStatus = loop_support_root.pushUnsafeNoRetryStatus;
    pub const recoveryElapsedNs = loop_support_root.recoveryElapsedNs;
    pub const recoveryPauseRequested = loop_support_root.recoveryPauseRequested;
    pub const recoveryRequiredAction = loop_support_root.recoveryRequiredAction;
    pub const recoverySelectionChanged = loop_support_root.recoverySelectionChanged;
    pub const registered_request_union_schema = loop_support_root.registered_request_union_schema;
    pub const rejectPermissionForLiveAuthority = loop_support_root.rejectPermissionForLiveAuthority;
    pub const releaseParallelSkillPreparations = loop_support_root.releaseParallelSkillPreparations;
    pub const releaseSkillPreparation = loop_support_root.releaseSkillPreparation;
    pub const repeated_malformed_arguments_notice = loop_support_root.repeated_malformed_arguments_notice;
    pub const repeated_terminal_validation_notice = loop_support_root.repeated_terminal_validation_notice;
    pub const reportProviderExecutedUsage = loop_support_root.reportProviderExecutedUsage;
    pub const resolveLiveToolAuthority = loop_support_root.resolveLiveToolAuthority;
    pub const i18n = loop_support_root.i18n;
    pub const restorePromptAfterTerminalFailure = loop_support_root.restorePromptAfterTerminalFailure;
    pub const restoredConsumedAttempts = loop_support_root.restoredConsumedAttempts;
    pub const restoredRecoveryCause = loop_support_root.restoredRecoveryCause;
    pub const restoredRecoveryStrategy = loop_support_root.restoredRecoveryStrategy;
    pub const restoredRecoveryToolEvidence = loop_support_root.restoredRecoveryToolEvidence;
    pub const retainCompletedResultInTurnArena = loop_support_root.retainCompletedResultInTurnArena;
    pub const reviewFeedbackMemory = loop_support_root.reviewFeedbackMemory;
    pub const runtime_agent = loop_support_root.runtime_agent;
    pub const runtime_assistant_stream = loop_support_root.runtime_assistant_stream;
    pub const runtime_context_compaction = loop_support_root.runtime_context_compaction;
    pub const runtime_context_deltas = loop_support_root.runtime_context_deltas;
    pub const runtime_deps = loop_support_root.runtime_deps;
    pub const runtime_execution_memory = loop_support_root.runtime_execution_memory;
    pub const runtime_finalization = loop_support_root.runtime_finalization;
    pub const runtime_gateway_step = loop_support_root.runtime_gateway_step;
    pub const runtime_interruption = loop_support_root.runtime_interruption;
    pub const runtime_lifecycle = loop_support_root.runtime_lifecycle;
    pub const runtime_parallel_execution = loop_support_root.runtime_parallel_execution;
    pub const runtime_prompt_context = loop_support_root.runtime_prompt_context;
    pub const runtime_telemetry = loop_support_root.runtime_telemetry;
    pub const runtime_tool_admission = loop_support_root.runtime_tool_admission;
    pub const runtime_tool_batch = loop_support_root.runtime_tool_batch;
    pub const runtime_tool_presentation = loop_support_root.runtime_tool_presentation;
    pub const runtime_look_contracts = loop_support_root.runtime_look_contracts;
    pub const semanticAttemptLimit = loop_support_root.semanticAttemptLimit;
    pub const session_runtime = loop_support_root.session_runtime;
    pub const settleFailedContextGate = loop_support_root.settleFailedContextGate;
    pub const settle_deferred_tool_starts = loop_support_root.settle_deferred_tool_starts;
    pub const shouldRecoverContextOverflow = loop_support_root.shouldRecoverContextOverflow;
    pub const shouldRejectRecoveryAuthority = loop_support_root.shouldRejectRecoveryAuthority;
    pub const skillPreparationFailure = loop_support_root.skillPreparationFailure;
    pub const skill_contract = loop_support_root.skill_contract;
    pub const snapcompact_compaction = loop_support_root.snapcompact_compaction;
    pub const snapcompact_overflow = loop_support_root.snapcompact_overflow;
    pub const snapshotRootPermissionMode = loop_support_root.snapshotRootPermissionMode;
    pub const std = loop_support_root.std;
    pub const streamCompletion = loop_support_root.streamCompletion;
    pub const streamCompletionPtr = loop_support_root.streamCompletionPtr;
    pub const streamFailure = loop_support_root.streamFailure;
    pub const streamReplaySafe = loop_support_root.streamReplaySafe;
    pub const streamSucceeded = loop_support_root.streamSucceeded;
    pub const stripHandoffFrames = loop_support_root.stripHandoffFrames;
    pub const tool_dispatch = loop_support_root.tool_dispatch;
    pub const tool_mcp_runtime = loop_support_root.tool_mcp_runtime;
    pub const tool_preparation = loop_support_root.tool_preparation;
    pub const tool_result_errors = loop_support_root.tool_result_errors;
    pub const tooling_tool_admission = loop_support_root.tooling_tool_admission;
    pub const traceRouteFailure = loop_support_root.traceRouteFailure;
    pub const types = loop_support_root.types;
    pub const unsafeNoRetryReason = loop_support_root.unsafeNoRetryReason;
    pub const visionPolicy = loop_support_root.visionPolicy;
    pub const wait_for_recovery_deadline = loop_support_root.wait_for_recovery_deadline;
    pub const with_replyable_conversation_tail = loop_support_root.with_replyable_conversation_tail;
};

fn processQueuedPromptLoop(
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
    capture_request: ?*RootRequestCapture,
) !void {
    var turn: @import("prompt_loop_state.zig").State(LoopSupport).Turn = .{
        .deps = deps,
        .semantic_presentation = semantic_presentation,
        .lifecycle = lifecycle,
        .config = config,
        .job = job,
        .skills = skills,
        .initial_request_capabilities = initial_request_capabilities,
        .base_nested_terminal_advertised = base_nested_terminal_advertised,
        .base_nested_subagent_advertised = base_nested_subagent_advertised,
        .finalization = finalization,
        .arena = arena,
        .turn_id = turn_id,
        .trace_ctx = config.telemetry_ctx,
        .stable_prefix_ptr = stable_prefix_ptr,
        .history_messages_ptr = history_messages_ptr,
        .within_turn_suffix_ptr = within_turn_suffix_ptr,
        .overlay_arena_state = overlay_arena_state,
        .local_grants_ptr = local_grants_ptr,
        .completed_tool_names_ptr = completed_tool_names_ptr,
        .summary_accumulator_ptr = summary_accumulator_ptr,
        .finish_trace_ptr = finish_trace_ptr,
        .interrupted_persisted_ptr = interrupted_persisted_ptr,
        .current_user_message = current_user_message,
        .stop_state = stop_state,
        .agent = agent,
        .capture_request = capture_request,
    };
    _ = try @import("prompt_loop.zig").Phases(LoopSupport).run(&turn);
}

test "first provider preflight reuses the byte-equivalent prepared prompt without allocation" {
    const State = @import("prompt_loop_state.zig").State(LoopSupport);
    const ProviderPhases = @import("prompt_loop_provider.zig").Phases(LoopSupport);
    const Fixture = struct {
        fn build(t: *const State.Turn, s: *const State.Step) !ProviderPromptProjection {
            return build_provider_prompt_with_response_language_control(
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
        }

        fn expect_equal(expected: ProviderPromptProjection, actual: ProviderPromptProjection) !void {
            try std.testing.expectEqualDeep(expected.instructions.items, actual.instructions.items);
            try std.testing.expectEqualDeep(expected.messages.items, actual.messages.items);
            try std.testing.expectEqual(expected.current_user_index, actual.current_user_index);
        }
    };
    for ([_]runtime_config.TurnOrigin{ .root, .subagent }) |origin| {
        for ([_]bool{ false, true }) |guide| {
            for ([_]bool{ false, true }) |compacted| {
                var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var cancel = std.atomic.Value(bool).init(false);
                // This phase borrows only the prompt inputs, not the runtime,
                // stream, or tool-execution fields of the enclosing state.
                var turn: State.Turn = undefined;
                turn.config = .{
                    .system_prompt = "stable",
                    .gateway_retry_count = 0,
                    .gateway_chat_url = "",
                    .agent_step_limit = 1,
                    .cancel_flag = &cancel,
                    .origin = origin,
                    .guide_response_language = guide,
                };
                turn.stable_prefix = .empty;
                try turn.stable_prefix.append(arena, .{ .role = .system, .content = "stable" });
                turn.history_messages = .empty;
                try turn.history_messages.appendSlice(arena, &.{
                    .{ .role = .user, .content = "earlier question" },
                    .{ .role = .assistant, .content = "earlier answer" },
                });
                turn.current_user_effective = .{ .role = .user, .content = "current question" };
                turn.within_turn_suffix = .empty;
                try turn.within_turn_suffix.appendSlice(arena, &.{
                    .{ .role = .assistant, .content = "previous step" },
                    .{ .role = .user, .content = "steering" },
                });
                turn.active_compaction_handoff = if (compacted) .{ .role = .user, .content = "handoff", .context_origin = .handoff } else null;
                turn.active_compaction_history_tail = &.{.{ .role = .assistant, .content = "retained history" }};
                turn.compacted_suffix_len = if (compacted) 1 else 0;
                turn.compacted_suffix_replay_strip_end = if (compacted) 2 else 0;
                var step: State.Step = .{};
                step.overlay_arena = arena;
                step.ephemeral_overlay = .empty;
                try step.ephemeral_overlay.append(arena, .{ .role = .system, .content = "runtime overlay" });
                step.provider_prompt = try Fixture.build(&turn, &step);
                step.gateway_instructions = step.provider_prompt.instructions;
                step.gateway_messages = step.provider_prompt.messages;
                step.current_user_message_index = step.provider_prompt.current_user_index;
                // The old first preflight rebuilt these identical inputs.
                const old_first_request = try Fixture.build(&turn, &step);
                const original_instructions = step.gateway_instructions.items.ptr;
                const original_messages = step.gateway_messages.items.ptr;
                var deny_allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
                step.overlay_arena = deny_allocations.allocator();
                try std.testing.expectEqual(.proceed, try ProviderPhases.prepare_provider_prompt(&turn, &step));
                try std.testing.expect(!step.first_request);
                try std.testing.expectEqual(@as(usize, 0), deny_allocations.alloc_index);
                try std.testing.expect(original_instructions == step.gateway_instructions.items.ptr);
                try std.testing.expect(original_messages == step.gateway_messages.items.ptr);
                try Fixture.expect_equal(old_first_request, step.provider_prompt);
                try std.testing.expectEqualDeep(old_first_request.instructions.items, step.gateway_instructions.items);
                try std.testing.expectEqualDeep(old_first_request.messages.items, step.gateway_messages.items);
                try std.testing.expectEqual(old_first_request.current_user_index, step.current_user_message_index);

                // Retries retain the old rebuilding path, including new
                // steering and compaction state.
                step.overlay_arena = arena;
                try turn.within_turn_suffix.append(arena, .{ .role = .user, .content = "new retry steering" });
                turn.active_compaction_handoff = .{ .role = .user, .content = "new handoff", .context_origin = .handoff };
                turn.compacted_suffix_len = 1;
                turn.compacted_suffix_replay_strip_end = 2;
                const expected_retry = try Fixture.build(&turn, &step);
                try std.testing.expectEqual(.proceed, try ProviderPhases.prepare_provider_prompt(&turn, &step));
                try Fixture.expect_equal(expected_retry, step.provider_prompt);
                try std.testing.expectEqualDeep(expected_retry.instructions.items, step.gateway_instructions.items);
                try std.testing.expectEqualDeep(expected_retry.messages.items, step.gateway_messages.items);
                try std.testing.expectEqual(expected_retry.current_user_index, step.current_user_message_index);
            }
        }
    }
}

fn finishFailedTurnWithNotice(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary_accumulator: *runtime_telemetry.TurnSummaryAccumulator,
    stop_state: *CommonStopState,
    finish_trace: *PromptFinishTrace,
    notice: []const u8,
    trace_outcome: []const u8,
) !void {
    try deps.push_text(deps.ctx, .{ .operational = notice });
    try deps.push_text(deps.ctx, .{ .operational = "\n" });
    if (stop_state.retained_candidate != null) {
        const assistant_text = try runtime_finalization.stopTerminalText(
            arena,
            stop_state.retained_candidate,
            notice,
        );
        stop_state.terminal_materializing = true;
        try finishCommonAssistantTerminal(
            deps,
            finalization,
            arena,
            job,
            current_turn_messages,
            summary_accumulator,
            assistant_text,
            .failed,
            null,
            finish_trace,
            trace_outcome,
            null,
        );
        return;
    }
    const execution_memory = try runtime_execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    const completed_summary = summary_accumulator.finish();
    var turn: HistoryTurn = .{ .assistant = .{
        .user = job.borrowedUserTurn(),
        .assistant = @constCast(notice),
        .execution = try finalization.finishedExecution(arena, execution_memory),
    } };
    types.setHistoryTurnSummary(&turn, completed_summary);
    try deps.propagate_history_turn(deps.ctx, turn);
    try finalization.finish(.failed, null, .{
        .turn = try types.dupeHistoryTurn(std.heap.c_allocator, finalization.presentationTurn(turn, execution_memory)),
        .summary = completed_summary,
    });
    finish_trace.finish(trace_outcome);
}

pub fn finishCommonAssistantTerminal(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary_accumulator: *runtime_telemetry.TurnSummaryAccumulator,
    assistant_text: runtime_finalization.TerminalText,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finish_trace: *PromptFinishTrace,
    trace_outcome: []const u8,
    assistant_response: ?ChatMessage,
) !void {
    const execution_memory = try runtime_execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    const history_text = assistant_text.history;
    const presentation_text = if (assistant_text.presentation) |text|
        if (std.mem.eql(u8, history_text, text)) null else text
    else
        null;
    const replay = if (assistant_response) |response| try @import("../execution_memory.zig").dupeUnchangedProviderReplay(
        arena,
        response.provider_replay,
        response.content,
        history_text,
        response.tool_calls,
        &.{},
    ) else null;
    try finishCommonAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution_memory,
        summary_accumulator,
        history_text,
        outcome,
        disposition,
        finish_trace,
        trace_outcome,
        replay,
        presentation_text,
        if (assistant_response) |response| response.created_at_ms else null,
    );
}

fn finishCommonAssistantTerminalWithExecution(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution_memory: types.ExecutionMemory,
    summary_accumulator: *runtime_telemetry.TurnSummaryAccumulator,
    assistant_text: []const u8,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finish_trace: *PromptFinishTrace,
    trace_outcome: []const u8,
    replay: ?types.ProviderReplay,
    presentation_text: ?[]const u8,
    assistant_created_at_ms: ?i64,
) !void {
    try runtime_finalization.finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution_memory,
        summary_accumulator,
        assistant_text,
        outcome,
        disposition,
        finish_trace,
        trace_outcome,
        replay,
        presentation_text,
        assistant_created_at_ms,
    );
}

pub fn copyLatestStopPartial(
    alloc: Allocator,
    stop_state: *CommonStopState,
    partial: []const u8,
) Allocator.Error!void {
    stop_state.latest_partial = if (partial.len == 0)
        null
    else
        try mem_utils.dupe(alloc, partial);
}

test "look calls with malformed duplicate unauthorized mixed or path sources settle no image ids" {
    const catalog = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("authorized.png"), .media_type = @constCast("image/png") }};
    const cases = [_]struct { arguments: []const u8, integrity: types.ToolArgumentIntegrity = .valid }{
        .{ .arguments = "{\"image_ids\":[1]", .integrity = .malformed_json },
        .{ .arguments = "{\"image_ids\":[1,1],\"focus\":\"inspect\"}" },
        .{ .arguments = "{\"image_ids\":[2],\"focus\":\"inspect\"}" },
        .{ .arguments = "{\"image_ids\":[1,2],\"focus\":\"inspect\"}" },
        .{ .arguments = "{\"image_ids\":[2,1],\"focus\":\"inspect\"}" },
        .{ .arguments = "{\"paths\":[\"photo.png\"],\"focus\":\"inspect\"}" },
    };
    var settled_ids: std.ArrayList(usize) = .empty;
    defer settled_ids.deinit(std.testing.allocator);
    try settled_ids.append(std.testing.allocator, 99);
    for (cases) |case| {
        try std.testing.expect(!try appendAuthorizedLookAttemptIds(std.testing.allocator, &settled_ids, .{
            .id = "look",
            .name = "look",
            .arguments_json = case.arguments,
            .argument_integrity = case.integrity,
            .provenance = .reirin_local,
        }, &catalog));
        try std.testing.expectEqualSlices(usize, &.{99}, settled_ids.items);
    }
}

test "code mode action presentation hides source and preserves terminal observations" {
    try test_tier.requireSlow();
    if (!code_action_runtime.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unsupported on this target");
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    for ([_]struct { source: []const u8, outcome: types.ToolOutcomeKind, finish_reason: ?types.ProviderFinishReason = null }{
        .{ .source = "Plan.\n<reirin_code>return {kind:'failed', value:'finished'};</reirin_code>", .outcome = .completed },
        .{ .source = "Plan.\n<reirin_code>throw Error('finished');</reirin_code>", .outcome = .failed },
        .{ .source = "Plan.\n<reirin_code>const = ;</reirin_code>", .outcome = .failed },
        .{ .source = "Plan.\n<reirin_code>return 1;", .outcome = .failed },
        .{ .source = "Plan.\n<reirin_code>return 1;</reirin_code>", .outcome = .failed, .finish_reason = .length },
    }) |case| {
        for ([_]bool{ false, true }) |streamed| {
            const chunks = [_][]const u8{case.source};
            const completions = [_]support.FakeCompletion{
                .{ .content = case.source, .chunks = if (streamed) &chunks else &.{}, .finish_reason = case.finish_reason },
                .{ .content = "Finished." },
            };
            var gateway = support.FakeGateway.init(alloc, &completions);
            defer gateway.deinit();
            gateway.allow_assistant_tail_continuation = true;
            var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
            defer fake_deps.deinit();
            var fixture = support.PromptFixture{};
            var config = fixture.config();
            config.tool_call_mode = .code;
            try support.runFakePrompt(&gateway, &fake_deps, config, fixture.job());

            var card_id: ?[]const u8 = null;
            var terminals: usize = 0;
            for (fake_deps.lifecycle_events.items) |event| switch (event) {
                .provisional => |started| {
                    if (!std.mem.eql(u8, started.tool_name orelse "", "code_action")) continue;
                    try std.testing.expect(card_id == null);
                    card_id = started.id.call_id;
                },
                .terminal => |terminal| {
                    const id = card_id orelse continue;
                    if (!std.mem.eql(u8, terminal.id.call_id, id)) continue;
                    try std.testing.expectEqual(case.outcome, terminal.outcome.kind);
                    terminals += 1;
                },
                else => {},
            };
            try std.testing.expect(card_id != null);
            try std.testing.expectEqual(@as(usize, 1), terminals);
            for (fake_deps.texts.items) |text| {
                try std.testing.expect(std.mem.find(u8, text, "<reirin_code") == null);
                try std.testing.expect(std.mem.find(u8, text, "return {kind") == null);
                try std.testing.expect(std.mem.find(u8, text, "throw Error") == null);
                try std.testing.expect(std.mem.find(u8, text, "const =") == null);
            }
            const sources = try std.mem.concat(alloc, u8, fake_deps.assistant_sources.items);
            defer alloc.free(sources);
            try std.testing.expect(std.mem.find(u8, sources, case.source) != null);
            var retained_source = false;
            for (fake_deps.history_turns.items) |turn| {
                for (turn.assistant.execution.tool_steps) |step| {
                    const text = step.assistant orelse continue;
                    if (!std.mem.startsWith(u8, text, "[Code action record;")) continue;
                    const json_start = std.mem.findScalar(u8, text, '\n') orelse return error.MissingCodeRecord;
                    const record = try std.json.parseFromSlice(struct { kind: []const u8, value: []const u8 }, alloc, text[json_start + 1 ..], .{ .ignore_unknown_fields = true });
                    defer record.deinit();
                    if (std.mem.eql(u8, record.value.kind, "source")) {
                        try std.testing.expectEqualStrings(case.source, record.value.value);
                        retained_source = true;
                    }
                }
            }
            try std.testing.expect(retained_source);
        }
    }
}

test "code mode preserves child outcomes when interruption fails the action" {
    try test_tier.requireSlow();
    if (!code_action_runtime.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unsupported on this target");
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |interrupted| {
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .content = "<reirin_code>await tools.call('read_file',{path:'first'}); await tools.call('read_file',{path:'second'}); return 'done';</reirin_code>" },
            .{ .content = "Finished." },
        });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake_deps.deinit();
        var fixture = support.PromptFixture{};
        if (interrupted) fake_deps.cancel_on_execute = &fixture.cancel_flag;
        var config = fixture.config();
        config.tool_call_mode = .code;
        try support.runFakePrompt(&gateway, &fake_deps, config, fixture.job());

        var card_id: ?[]const u8 = null;
        var card_terminals: usize = 0;
        var child_starts: usize = 0;
        var child_terminals: usize = 0;
        for (fake_deps.lifecycle_events.items) |event| switch (event) {
            .provisional => |started| {
                if (!std.mem.eql(u8, started.tool_name orelse "", "code_action")) continue;
                try std.testing.expect(card_id == null);
                card_id = started.id.call_id;
            },
            .authoritative_started => |started| {
                if (!std.mem.eql(u8, started.tool_name, "read_file")) continue;
                try std.testing.expect(!std.mem.eql(u8, started.id.call_id, card_id orelse return error.MissingCodeCard));
                child_starts += 1;
            },
            .terminal => |terminal| {
                if (std.mem.eql(u8, terminal.id.call_id, card_id orelse continue)) {
                    try std.testing.expectEqual(if (interrupted) types.ToolOutcomeKind.failed else .completed, terminal.outcome.kind);
                    card_terminals += 1;
                } else {
                    try std.testing.expectEqual(types.ToolOutcomeKind.completed, terminal.outcome.kind);
                    child_terminals += 1;
                }
            },
            else => {},
        };
        try std.testing.expect(card_id != null);
        try std.testing.expectEqual(@as(usize, 1), card_terminals);
        try std.testing.expectEqual(@as(usize, if (interrupted) 1 else 2), child_starts);
        try std.testing.expectEqual(child_starts, child_terminals);
        const turn_finished_index = support.logIndex(&fake_deps, "event:turn_finished") orelse return error.MissingTurnFinalization;
        for (fake_deps.log.items, 0..) |entry, index| {
            if (std.mem.startsWith(u8, entry, "status:finished:")) try std.testing.expect(index < turn_finished_index);
        }
    }
}

test "code mode streamed cancellation terminates the card without executing source" {
    try test_tier.requireSlow();
    if (!code_action_runtime.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unsupported on this target");
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    const source = "<reirin_code>await tools.call('read_file',{path:'must-not-run'});";
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{source}, .cancel_after_chunks = true }});
    defer gateway.deinit();
    var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake_deps.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    try support.runFakePrompt(&gateway, &fake_deps, config, fixture.job());

    var card_id: ?[]const u8 = null;
    var terminals: usize = 0;
    for (fake_deps.lifecycle_events.items) |event| switch (event) {
        .provisional => |started| {
            if (!std.mem.eql(u8, started.tool_name orelse "", "code_action")) continue;
            try std.testing.expect(card_id == null);
            card_id = started.id.call_id;
        },
        .terminal => |terminal| {
            if (!std.mem.eql(u8, terminal.id.call_id, card_id orelse continue)) continue;
            try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
            terminals += 1;
        },
        else => {},
    };
    try std.testing.expect(card_id != null);
    try std.testing.expectEqual(@as(usize, 1), terminals);
    try std.testing.expectEqual(@as(usize, 0), fake_deps.executed_names.items.len);
    try std.testing.expectEqualStrings(source, fake_deps.history_turns.items[0].interrupted.assistant.?);
    const turn_finished_index = support.logIndex(&fake_deps, "event:turn_finished") orelse return error.MissingTurnFinalization;
    for (fake_deps.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) try std.testing.expect(index < turn_finished_index);
    }
}

test "subagent turns pin their stable prefix and deliver later instruction changes as tail reminders" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "First child reply." },
        .{ .content = "Second child reply." },
    });
    defer gateway.deinit();
    var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake_deps.deinit();
    var deps = fake_deps.deps();
    deps.agent_stream_provider = gateway.provider();
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    config.system_prompt = "Original child system prompt.";
    const lifecycle = support.testLifecycleContext(@import("../../hooks/hooks.zig").RuntimeView.empty(), alloc, config.workspace_root);
    try processAgentPrompt(&agent, &deps, null, lifecycle, config, fixture.job());
    try std.testing.expect(agent.prefixIsPinned());

    config.system_prompt = "Updated child system prompt.";
    var second_job = fixture.job();
    second_job.turn_id = 2;
    second_job.prompt = @constCast("Follow-up child prompt.");
    try processAgentPrompt(&agent, &deps, null, lifecycle, config, second_job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "Original child system prompt.") != null);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "Updated child system prompt.") != null);
}

test "forked subagent inherits parent snapshot instructions and messages byte-for-byte" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "Forked child summary." },
    });
    defer gateway.deinit();
    var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake_deps.deinit();
    const parent_instructions = [_]ChatMessage{
        .{ .role = .system, .content = "Parent frozen system instructions." },
    };
    const parent_messages = [_]ChatMessage{
        .{ .role = .user, .content = "Parent root task." },
        .{ .role = .assistant, .content = "Parent inspected workspace." },
    };
    var parent_snapshot = try review_scope.Snapshot.init(
        alloc,
        gateway.provider(),
        .host_managed,
        null,
        .{
            .model = "test-model",
            .instructions = &parent_instructions,
            .messages = &parent_messages,
            .tools = .{},
            .tool_choice = .auto,
            .provider_options = .{},
        },
    );
    defer parent_snapshot.deinit();

    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    config.system_prompt = "Unused cold system prompt.";
    config.guide_response_language = false;
    config.forked_parent_prefix = &parent_snapshot;
    var job = fixture.job();
    job.prompt = @constCast("<subagent_lifecycle>\nChild guidance.\n</subagent_lifecycle>\n\nInspect module X.");
    try support.runFakePrompt(&gateway, &fake_deps, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[0];
    const sys_pos = std.mem.find(u8, body, "Parent frozen system instructions.") orelse return error.TestUnexpectedResult;
    const root_pos = std.mem.find(u8, body, "Parent root task.") orelse return error.TestUnexpectedResult;
    const child_pos = std.mem.find(u8, body, "Inspect module X.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(sys_pos < root_pos);
    try std.testing.expect(root_pos < child_pos);
    try std.testing.expect(std.mem.find(u8, body, "Unused cold system prompt.") == null);
}
