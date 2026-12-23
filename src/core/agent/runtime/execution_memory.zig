const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../shared/mem_utils.zig");
const configured_provider = @import("../../config/configured_provider.zig");
const model_provider = @import("../../config/model_provider.zig");
const otel = @import("../../telemetry/telemetry.zig");
const types = @import("../../shared/types.zig");
const execution_memory_helpers = @import("../execution_memory.zig");
const result_store = @import("../../session/result_store.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const command_output_content = @import("../../tooling/command_output_content.zig");
const io_mod = @import("../../shared/io.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const text_utils = @import("../../shared/text_utils.zig");

const runtime_config = @import("config.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");

const Allocator = std.mem.Allocator;

comptime {
    std.debug.assert(command_replay_store.model_handle_notice_reserve_bytes < tool_result_limits.min_configured_tool_result_bytes);
}
const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;
const Config = runtime_config.Config;
const ToolExecutionStatus = runtime_tool_contracts.ToolExecutionStatus;

const steering_open = types.steering_open;
const steering_close = types.steering_close;
const parent_steering_open = types.parent_steering_open;
const parent_steering_close = types.parent_steering_close;

pub fn parentSteeringMessage(alloc: Allocator, text: []const u8) ![]u8 {
    return @constCast(try types.steeringModelText(alloc, text, .parent_agent));
}

pub fn steeringMessage(alloc: Allocator, text: []const u8) ![]u8 {
    return @constCast(try types.steeringModelText(alloc, text, .root_user));
}

/// The raw authority slice borrows the owned model envelope, not the drained
/// queue buffer, whose allocator may reset before the next action boundary.
pub fn rootUserSteeringMessage(alloc: Allocator, text: []const u8) !ChatMessage {
    const content = try steeringMessage(alloc, text);
    return .{
        .role = .user,
        .content = content,
        .created_at_ms = io_mod.milliTimestamp(),
        .root_user_steering = content[steering_open.len .. content.len - steering_close.len],
        .steering_delivery = .root_user,
    };
}

/// Follow-ups join the current turn as ordinary user input. The raw authority
/// lane also retains their exact bytes through checkpoints and execution replay.
pub fn rootUserFollowUpMessage(alloc: Allocator, text: []const u8) !ChatMessage {
    const content = try mem_utils.dupe(alloc, text);
    return .{ .role = .user, .content = content, .created_at_ms = io_mod.milliTimestamp(), .root_user_steering = content };
}

test "execution reconstruction preserves each event timestamp and published reminder bytes" {
    const alloc = std.testing.allocator;
    const call = toolCall("read", "read_file", "{}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "step", .created_at_ms = 101, .tool_step_created_at_ms = 102, .tool_calls = &.{call} },
        .{ .role = .tool, .content = "done", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        .{ .role = .assistant, .content = "prefix", .created_at_ms = 202 },
        .{
            .role = .user,
            .content = "model-only reminder",
            .created_at_ms = 303,
            .host_reminder = .{ .kind = .continuation, .id = "continuation:1:1" },
            .host_reminder_notice = "Continuing: published notice",
        },
    };
    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(?i64, 102), memory.tool_steps[0].created_at_ms);
    try std.testing.expectEqual(@as(?i64, 101), memory.tool_steps[0].assistant_created_at_ms);
    try std.testing.expectEqual(@as(?i64, 202), memory.steering[0].assistant_prefix_created_at_ms);
    try std.testing.expectEqual(@as(?i64, 303), memory.steering[0].created_at_ms);
    try std.testing.expectEqualStrings("Continuing: published notice", memory.steering[0].host_reminder_notice.?);
    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try @import("../../session/session.zig").appendExecutionMemoryChatMessages(alloc, &replay, memory);
    const rebuilt = try buildExecutionMemory(alloc, replay.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(memory.tool_steps[0].created_at_ms, rebuilt.tool_steps[0].created_at_ms);
    try std.testing.expectEqual(memory.tool_steps[0].assistant_created_at_ms, rebuilt.tool_steps[0].assistant_created_at_ms);
    try std.testing.expectEqual(memory.steering[0].created_at_ms, rebuilt.steering[0].created_at_ms);
    try std.testing.expectEqual(memory.steering[0].assistant_prefix_created_at_ms, rebuilt.steering[0].assistant_prefix_created_at_ms);
    try std.testing.expectEqualStrings(memory.steering[0].host_reminder_notice.?, rebuilt.steering[0].host_reminder_notice.?);
}

test "plain root followup preserves owned authority and unwrapped execution replay" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var source = "plain question".*;
    const message = try rootUserFollowUpMessage(alloc, &source);
    defer alloc.free(message.content.?);
    @memset(&source, 'x');
    try std.testing.expectEqualStrings("plain question", message.content.?);
    try std.testing.expectEqualStrings("plain question", message.root_user_steering.?);
    const memory = try buildExecutionMemory(alloc, &.{message});
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqualStrings("plain question", memory.steering[0].text);
    try std.testing.expect(memory.steering[0].root_user_authority);
    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &replay, memory);
    try std.testing.expectEqualStrings("plain question", replay.items[0].content.?);
    try std.testing.expectEqualStrings("plain question", replay.items[0].root_user_steering.?);
}

test "parent steering preserves exact model bytes with raw persisted feedback" {
    const alloc = std.testing.allocator;
    const message = try parentSteeringMessage(alloc, "review this change");
    defer alloc.free(message);
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = message }};
    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqualStrings("review this change", memory.steering[0].text);
    try std.testing.expectEqual(types.SteeringDeliveryForm.parent_agent, memory.steering[0].delivery);
    try std.testing.expectEqual(@as(usize, 0), memory.steering[0].after_tool_step_count);
    try std.testing.expect(!memory.steering[0].root_user_authority);
    const session = @import("../../session/session.zig");
    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &replay, memory);
    defer alloc.free(replay.items[0].content.?);
    try std.testing.expectEqualStrings(message, replay.items[0].content.?);
    const rebuilt = try buildExecutionMemory(alloc, replay.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqualStrings("review this change", rebuilt.steering[0].text);
    try std.testing.expectEqual(types.SteeringDeliveryForm.parent_agent, rebuilt.steering[0].delivery);
}

test "typed root steering keeps owned raw authority through execution recovery" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var source = "exact update".*;
    var message = try rootUserSteeringMessage(alloc, &source);
    message.presentation_id = "draft-origin-3";
    defer alloc.free(message.content.?);
    @memset(&source, 'x');
    try std.testing.expectEqualStrings("exact update", message.root_user_steering.?);
    const memory = try buildExecutionMemory(alloc, &.{message});
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expect(memory.steering[0].root_user_authority);
    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &replay, memory);
    defer alloc.free(replay.items[0].content.?);
    try std.testing.expectEqualStrings(message.content.?, replay.items[0].content.?);
    try std.testing.expectEqual(types.SteeringDeliveryForm.root_user, memory.steering[0].delivery);
    try std.testing.expectEqualStrings("exact update", replay.items[0].root_user_steering.?);
    const copied = try types.dupePersistedSteering(alloc, memory.steering);
    defer types.freePersistedSteering(alloc, copied);
    try std.testing.expect(copied[0].root_user_authority);
    try std.testing.expectEqualStrings("draft-origin-3", memory.steering[0].presentation_id.?);
    try std.testing.expectEqualStrings("draft-origin-3", replay.items[0].presentation_id.?);
    try std.testing.expectEqualStrings("draft-origin-3", copied[0].presentation_id.?);
    try std.testing.expect(memory.steering[0].presentation_id.?.ptr != message.presentation_id.?.ptr);
    try std.testing.expect(copied[0].presentation_id.?.ptr != memory.steering[0].presentation_id.?.ptr);
}

test "restored steering survives execution memory round trips" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var calls = [_]ToolCall{toolCall("restored", "read_file", "{\"path\":\"fixture\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("restored"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Checking the file"),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("root update"), .after_tool_step_count = 0 },
        .{ .text = @constCast("parent-agent feedback, not new user authority:\n\nreview"), .after_tool_step_count = 1 },
    };
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{
        .tool_steps = &steps,
        .steering = &steering,
    });

    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), rebuilt.steering.len);
    try std.testing.expectEqualStrings("root update", rebuilt.steering[0].text);
    try std.testing.expectEqual(@as(usize, 0), rebuilt.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("parent-agent feedback, not new user authority:\n\nreview", rebuilt.steering[1].text);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.steering[1].after_tool_step_count);
    try std.testing.expect(messages.items[0].context_origin == .user_turn);
    try std.testing.expect(messages.items[3].context_origin == .user_turn);

    const offset = try retainedMessageOffset(messages.items, .{ .tool_steps = 1, .steering = 1 });
    const retained = try buildExecutionMemory(alloc, messages.items[offset..]);
    defer types.freeExecutionMemory(alloc, retained);
    try std.testing.expectEqual(@as(usize, 0), retained.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), retained.steering.len);
    try std.testing.expectEqualStrings("parent-agent feedback, not new user authority:\n\nreview", retained.steering[0].text);
}

test "plain persisted steering does not infer a delivery form from its text" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    const literal = try steeringMessage(alloc, "literal user text");
    defer alloc.free(literal);
    var steering = [_]types.PersistedSteering{.{ .text = literal, .after_tool_step_count = 0 }};
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{ .steering = &steering });
    try std.testing.expectEqualStrings(literal, messages.items[0].content.?);
    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqualStrings(literal, rebuilt.steering[0].text);
    try std.testing.expectEqual(types.SteeringDeliveryForm.plain, rebuilt.steering[0].delivery);
}

test "empty restored steering keeps its checkpoint boundary" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var steering = [_]types.PersistedSteering{.{ .text = @constCast(""), .after_tool_step_count = 0 }};
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{ .steering = &steering });
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expect(messages.items[0].context_origin == .ordinary);

    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.steering.len);
    try std.testing.expectEqualStrings("", rebuilt.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), try retainedMessageOffset(messages.items, .{ .steering = 1 }));
}

pub fn persistedStatusForCurrentReirinLocalResult(
    status: ToolExecutionStatus,
    output: []const u8,
) Allocator.Error!types.PersistedToolStatus {
    if (status == .failure) return .failure;
    return if (try tool_result_errors.isToolOutputError(output)) .failure else .success;
}

pub fn classifyProviderExecutedResultStatus(output: []const u8) Allocator.Error!types.PersistedToolStatus {
    return if (try tool_result_errors.isToolOutputError(output)) .failure else .success;
}

pub const CompactedExecutionBoundary = struct {
    tool_steps: usize = 0,
    steering: usize = 0,

    /// Borrows execution payloads; only the rebased steering slice uses arena.
    pub fn project(self: CompactedExecutionBoundary, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        var projected = execution;
        projected.tool_steps = execution.tool_steps[self.tool_steps..];
        projected.steering = execution.steering[self.steering..];
        projected.cot_reviews = try projectCotReviews(arena, execution.cot_reviews, self.tool_steps);
        if (self.tool_steps > 0 and projected.steering.len > 0) {
            projected.steering = try arena.dupe(types.PersistedSteering, projected.steering);
            for (projected.steering) |*item| {
                item.after_tool_step_count -= self.tool_steps;
            }
        }
        return projected;
    }
};

fn hasOpaqueReasoningDetails(parts_json: []const u8) bool {
    const key_pos = std.mem.find(u8, parts_json, "\"reasoning_details\"") orelse return false;
    const after_key = parts_json[key_pos + "\"reasoning_details\"".len ..];
    const colon = std.mem.indexOfScalar(u8, after_key, ':') orelse return false;
    const value = std.mem.trimStart(u8, after_key[colon + 1 ..], " \t\r\n");
    return std.mem.startsWith(u8, value, "[");
}

pub fn shouldStripCompactionTailReplay(
    protocol: ?configured_provider.Protocol,
    replay: types.ProviderReplay,
) bool {
    const proto = protocol orelse return false;
    return switch (proto) {
        .@"openai-chat-completions" => !hasOpaqueReasoningDetails(replay.parts_json),
        .@"openai-responses" => true,
        .@"anthropic-messages" => false,
    };
}

/// Strips stale pre-compaction `provider_replay` from the leading `strip_count`
/// retained tool steps of a finalized/checkpointed execution, without mutating
/// the caller's original `tool_steps` slice (which `presentationTurn` borrows).
pub fn stripCompactedRetainedToolStepReplay(
    arena: Allocator,
    execution: *types.ExecutionMemory,
    strip_count: usize,
    protocol: ?configured_provider.Protocol,
) Allocator.Error!void {
    const prefix_end = @min(strip_count, execution.tool_steps.len);
    if (prefix_end == 0 or protocol == null) return;
    var needs_strip = false;
    for (execution.tool_steps[0..prefix_end]) |step| {
        if (step.provider_replay) |replay| {
            if (shouldStripCompactionTailReplay(protocol, replay)) {
                needs_strip = true;
                break;
            }
        }
    }
    if (!needs_strip) return;

    var out: std.ArrayList(types.ToolExecutionStep) = try .initCapacity(arena, execution.tool_steps.len);
    var dropped_before = try arena.alloc(usize, execution.tool_steps.len + 1);
    var dropped: usize = 0;
    for (execution.tool_steps[0..prefix_end], 0..) |step, index| {
        dropped_before[index] = dropped;
        if (step.provider_replay) |replay| {
            if (shouldStripCompactionTailReplay(protocol, replay)) {
                var stripped = step;
                stripped.provider_replay = null;
                if (stripped.tool_calls.len == 0 and stripped.tool_results.len == 0 and
                    (stripped.assistant == null or stripped.assistant.?.len == 0))
                {
                    dropped += 1;
                    continue;
                }
                out.appendAssumeCapacity(stripped);
                continue;
            }
        }
        out.appendAssumeCapacity(step);
    }
    for (prefix_end..execution.tool_steps.len) |index| {
        dropped_before[index] = dropped;
    }
    dropped_before[execution.tool_steps.len] = dropped;
    out.appendSliceAssumeCapacity(execution.tool_steps[prefix_end..]);
    execution.tool_steps = out.items;

    if (dropped > 0) {
        if (execution.steering.len > 0) {
            const steering = try arena.dupe(types.PersistedSteering, execution.steering);
            for (steering) |*item| {
                const idx = @min(item.after_tool_step_count, dropped_before.len - 1);
                item.after_tool_step_count -= dropped_before[idx];
            }
            execution.steering = steering;
        }
        if (execution.cot_reviews.len > 0) {
            const reviews = try arena.dupe(types.PersistedCotReview, execution.cot_reviews);
            for (reviews) |*item| {
                const idx = @min(item.after_tool_step_count, dropped_before.len - 1);
                item.after_tool_step_count -= dropped_before[idx];
            }
            execution.cot_reviews = reviews;
        }
    }
}

/// Borrows review payloads; only the rebased descriptors are arena-owned.
pub fn projectCotReviews(arena: Allocator, reviews: []const types.PersistedCotReview, first_step: usize) ![]types.PersistedCotReview {
    var first: usize = 0;
    while (first < reviews.len and reviews[first].after_tool_step_count < first_step) : (first += 1) {}
    const projected = try arena.dupe(types.PersistedCotReview, reviews[first..]);
    for (projected) |*item| item.after_tool_step_count -= first_step;
    return projected;
}

pub fn completedStepCount(messages: []const ChatMessage) usize {
    var count: usize = 0;
    for (messages, 0..) |_, index| if (startsPersistedToolStep(messages, index)) {
        count += 1;
    };
    return count;
}

pub fn buildExecutionMemory(alloc: Allocator, within_turn_suffix: []const ChatMessage) !types.ExecutionMemory {
    var execution = try execution_memory_helpers.buildNormalChatExecutionMemory(
        alloc,
        within_turn_suffix,
    );
    errdefer types.freeExecutionMemory(alloc, execution);

    var steering: std.ArrayList(types.PersistedSteering) = .empty;
    errdefer {
        for (steering.items) |item| types.freePersistedSteeringItem(alloc, item);
        steering.deinit(alloc);
    }
    var tool_step_count: usize = 0;
    var assistant_prefix: ?[]const u8 = null;
    var assistant_prefix_created_at_ms: ?i64 = null;
    for (within_turn_suffix, 0..) |message, index| {
        if (startsPersistedToolStep(within_turn_suffix, index)) {
            tool_step_count += 1;
            assistant_prefix = null;
            assistant_prefix_created_at_ms = null;
        } else if (message.role == .assistant) {
            assistant_prefix = message.content;
            assistant_prefix_created_at_ms = message.created_at_ms;
        }
        if (message.role != .user) continue;
        const content = message.content orelse continue;
        const delivery: types.SteeringDeliveryForm = if (message.host_reminder != null)
            .plain
        else if (message.restored_steering or message.root_user_steering != null)
            message.steering_delivery
        else if (std.mem.startsWith(u8, content, parent_steering_open) and std.mem.endsWith(u8, content, parent_steering_close))
            .parent_agent
        else if (std.mem.startsWith(u8, content, steering_open) and std.mem.endsWith(u8, content, steering_close))
            .root_user
        else
            .plain;
        const text = if (message.root_user_steering) |user_steering|
            user_steering
        else if (delivery != .plain)
            steeringText(content).?
        else if (message.restored_steering or message.host_reminder != null)
            content
        else {
            assistant_prefix = null;
            assistant_prefix_created_at_ms = null;
            continue;
        };
        const copy = try mem_utils.dupe(alloc, text);
        errdefer mem_utils.free(alloc, copy);
        const presentation_id = if (message.presentation_id) |id| try mem_utils.dupe(alloc, id) else null;
        errdefer if (presentation_id) |id| mem_utils.free(alloc, id);
        const prefix_copy = if (assistant_prefix) |prefix| try mem_utils.dupe(alloc, prefix) else null;
        errdefer if (prefix_copy) |prefix| mem_utils.free(alloc, prefix);
        const reminder: ?types.HostReminderMeta = if (message.host_reminder) |meta| .{
            .kind = meta.kind,
            .id = try mem_utils.dupe(alloc, meta.id),
        } else null;
        errdefer if (reminder) |meta| mem_utils.free(alloc, meta.id);
        const notice = if (message.host_reminder_notice) |body| try mem_utils.dupe(alloc, body) else null;
        errdefer if (notice) |body| mem_utils.free(alloc, body);
        try steering.append(alloc, .{
            .text = copy,
            .presentation_id = presentation_id,
            .created_at_ms = message.created_at_ms,
            .assistant_prefix = prefix_copy,
            .assistant_prefix_created_at_ms = assistant_prefix_created_at_ms,
            .after_tool_step_count = tool_step_count,
            .delivery = delivery,
            .root_user_authority = message.root_user_steering != null and !message.host_continuation and message.host_reminder == null,
            .host_reminder = reminder,
            .host_reminder_notice = notice,
        });
        assistant_prefix = null;
        assistant_prefix_created_at_ms = null;
    }
    std.debug.assert(tool_step_count == execution.tool_steps.len);
    execution.steering = try steering.toOwnedSlice(alloc);
    return execution;
}

fn startsPersistedToolStep(messages: []const ChatMessage, assistant_index: usize) bool {
    const assistant = messages[assistant_index];
    if (assistant.role != .assistant) return false;
    if (assistant.tool_calls.len == 0) return assistant.provider_replay != null or assistant.standalone_response;
    var result_index = assistant_index + 1;
    while (result_index < messages.len and messages[result_index].role == .tool) : (result_index += 1) {
        const result_call_id = messages[result_index].tool_call_id orelse continue;
        for (assistant.tool_calls) |call| {
            if (std.mem.eql(u8, call.id, result_call_id)) return true;
        }
    }
    return false;
}

/// Locate the same complete-exchange cut in the original wire messages. Do not
/// rebuild retained tool results: their content and metadata remain untouched.
pub fn retainedMessageOffset(messages: []const ChatMessage, cut: CompactedExecutionBoundary) !usize {
    if (cut.tool_steps == 0 and cut.steering == 0) return 0;
    var steps: usize = 0;
    var steering: usize = 0;
    var prefix_start: usize = 0;
    for (messages, 0..) |message, index| {
        if (startsPersistedToolStep(messages, index)) {
            if (steps == cut.tool_steps and steering == cut.steering) return prefix_start;
            steps += 1;
            // Keep following continuation prompts, but not the completed reply.
            if (message.tool_calls.len == 0) prefix_start = index + 1;
        } else if (message.role == .user and message.content != null and
            (message.restored_steering or message.root_user_steering != null or message.host_reminder != null or steeringText(message.content.?) != null))
        {
            if (steps == cut.tool_steps and steering == cut.steering) return prefix_start;
            steering += 1;
            prefix_start = index + 1;
        }
        if (message.role == .tool) prefix_start = index + 1;
    }
    if (steps != cut.tool_steps or steering != cut.steering) return error.InvalidContextHistoryStart;
    return messages.len;
}

test "retained standalone cut rebuilds exactly the selected execution suffix" {
    const alloc = std.testing.allocator;
    const call = toolCall("retained", "read_file", "{\"path\":\"a.txt\"}");
    for ([_]bool{ false, true }) |with_replay| {
        const messages = [_]ChatMessage{
            .{
                .role = .assistant,
                .content = if (with_replay) null else "candidate",
                .standalone_response = !with_replay,
                .provider_replay = if (with_replay) .{
                    .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "test" },
                    .parts_json = "[{\"type\":\"reasoning\",\"text\":\"private\"}]",
                } else null,
            },
            .{ .role = .user, .content = "Continue the turn. reirin hook context:\nverify" },
            .{ .role = .assistant, .tool_calls = &.{call} },
            .{ .role = .tool, .content = "result", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        };
        const offset = try retainedMessageOffset(&messages, .{ .tool_steps = 1 });
        try std.testing.expectEqual(@as(usize, 1), offset);
        const retained = try buildExecutionMemory(alloc, messages[offset..]);
        defer types.freeExecutionMemory(alloc, retained);
        try std.testing.expectEqual(@as(usize, 1), retained.tool_steps.len);
        try std.testing.expectEqualStrings(call.id, retained.tool_steps[0].tool_calls[0].id);
        try std.testing.expect(retained.tool_steps[0].provider_replay == null);
    }
}

fn steeringText(content: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, content, parent_steering_open) and std.mem.endsWith(u8, content, parent_steering_close)) {
        // Persist only the typed feedback; delivery retains the sender envelope.
        return content[parent_steering_open.len .. content.len - parent_steering_close.len];
    }
    if (!std.mem.startsWith(u8, content, steering_open) or !std.mem.endsWith(u8, content, steering_close)) return null;
    return content[steering_open.len .. content.len - steering_close.len];
}

/// Keeps completed tool exchanges, plus durable steering and host reminders
/// independently. Permission feedback remains attached to retained results.
pub fn buildInterruptedExecutionMemory(
    alloc: Allocator,
    current_turn_messages: []const ChatMessage,
    active_tool_call: ?ToolCall,
) !types.ExecutionMemory {
    var filtered: std.ArrayList(ChatMessage) = .empty;
    defer filtered.deinit(alloc);
    try filtered.ensureTotalCapacity(alloc, current_turn_messages.len);
    var allocated_call_slices: std.ArrayList([]ToolCall) = .empty;
    defer {
        for (allocated_call_slices.items) |calls| mem_utils.free(alloc, calls);
        allocated_call_slices.deinit(alloc);
    }

    var active_group_index: ?usize = null;
    if (active_tool_call) |active| {
        for (current_turn_messages, 0..) |message, index| {
            for (message.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, active.id)) active_group_index = index;
            }
        }
    }
    var i: usize = 0;
    while (i < current_turn_messages.len) {
        const item = current_turn_messages[i];
        if (item.role != .assistant or item.tool_calls.len == 0) {
            try filtered.append(alloc, item);
            i += 1;
            continue;
        }

        var result_end = i + 1;
        while (result_end < current_turn_messages.len and
            current_turn_messages[result_end].role == .tool) : (result_end += 1)
        {}
        const result_messages = current_turn_messages[i + 1 .. result_end];
        var user_tail_end = result_end;
        while (user_tail_end < current_turn_messages.len and
            current_turn_messages[user_tail_end].role == .user) : (user_tail_end += 1)
        {}
        const user_tail = current_turn_messages[result_end..user_tail_end];

        var completed_count: usize = 0;
        for (item.tool_calls) |call| {
            if (active_tool_call) |active| {
                if (active_group_index == i and std.mem.eql(u8, call.id, active.id)) continue;
            }
            if (hasToolResultForCall(result_messages, call.id)) {
                completed_count += 1;
            }
        }

        if (item.provider_replay != null and completed_count != item.tool_calls.len) {
            otel.log(.warn, "session", .{}, "provider replay omitted reason=interrupted_incomplete_association source_calls={d} completed_calls={d}", .{ item.tool_calls.len, completed_count });
        }
        var completed_calls: []const ToolCall = &.{};
        if (completed_count > 0) {
            const calls = try alloc.alloc(ToolCall, completed_count);
            errdefer mem_utils.free(alloc, calls);
            try allocated_call_slices.append(alloc, calls);

            var completed_index: usize = 0;
            for (item.tool_calls) |call| {
                if (active_tool_call) |active| {
                    if (active_group_index == i and std.mem.eql(u8, call.id, active.id)) continue;
                }
                if (!hasToolResultForCall(result_messages, call.id)) continue;
                calls[completed_index] = call;
                completed_index += 1;
            }
            completed_calls = calls;

            var projected = item;
            projected.tool_calls = calls;
            if (completed_count != item.tool_calls.len) projected.provider_replay = null;
            filtered.appendAssumeCapacity(projected);
            for (result_messages) |result| {
                const result_call_id = result.tool_call_id orelse continue;
                if (execution_memory_helpers.findToolCallById(
                    calls,
                    result_call_id,
                ) != null) {
                    filtered.appendAssumeCapacity(result);
                }
            }
        }
        for (user_tail) |entry| {
            if (entry.host_reminder != null or entry.restored_steering or
                (entry.content != null and steeringText(entry.content.?) != null))
            {
                filtered.appendAssumeCapacity(entry);
                continue;
            }
            if (!entry.permission_feedback or completed_calls.len == 0) continue;
            if (entry.tool_call_id) |source_tool_call_id| {
                if (execution_memory_helpers.findToolCallById(completed_calls, source_tool_call_id) == null) {
                    continue;
                }
            }
            filtered.appendAssumeCapacity(entry);
        }
        i = user_tail_end;
    }

    return buildExecutionMemory(alloc, filtered.items);
}

pub fn retainCancelledCommandReplay(
    arena: Allocator,
    result_memory: ?types.ToolResultMemory,
    capture: ?*command_replay_store.Capture,
) !?types.CancelledCommandPresentation {
    if (capture) |candidate| {
        const replay: ?types.CommandOutputReplay = switch (candidate.policy()) {
            .required => blk: {
                const descriptor = try candidate.retainRequired(arena) orelse break :blk null;
                break :blk .{ .available = descriptor };
            },
            .best_effort => candidate.retain(arena),
        };
        if (replay) |retained| return .{ .output_replay = retained };
    }
    const replay = if (result_memory) |memory|
        memory.command_output_replay
    else
        null;
    return if (replay) |value| .{ .output_replay = value } else null;
}

test "interrupted execution keeps replay only for an unchanged completed batch" {
    const alloc = std.testing.allocator;
    const call = toolCall("completed", "read_file", "{\"path\":\"a.txt\"}");
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "test" },
        .parts_json = "[{\"type\":\"reasoning\",\"text\":\"kept\"},{\"type\":\"tool-call\",\"toolCallId\":\"completed\"}]",
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call}, .provider_replay = replay },
        .{ .role = .tool, .content = "result", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
    };
    const completed = try buildInterruptedExecutionMemory(alloc, &messages, null);
    defer types.freeExecutionMemory(alloc, completed);
    try std.testing.expectEqual(@as(usize, 1), completed.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, completed.tool_steps[0].provider_replay.?.parts_json);
    const cancelled = try buildInterruptedExecutionMemory(alloc, &messages, call);
    defer types.freeExecutionMemory(alloc, cancelled);
    try std.testing.expectEqual(@as(usize, 0), cancelled.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, messages[0].provider_replay.?.parts_json);
}

test "interrupted execution preserves a compacted prefix when later calls reuse an id" {
    const alloc = std.testing.allocator;
    const guidance = try steeringMessage(alloc, "Keep the original constraint.");
    defer alloc.free(guidance);
    const call = toolCall("reused", "read_file", "{\"path\":\"first.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = guidance },
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .content = "completed", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        .{ .role = .assistant, .tool_calls = &.{call} },
    };
    const interrupted = try buildInterruptedExecutionMemory(alloc, &messages, call);
    defer types.freeExecutionMemory(alloc, interrupted);
    try std.testing.expectEqual(@as(usize, 1), interrupted.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), interrupted.steering.len);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const boundary = CompactedExecutionBoundary{ .tool_steps = 1, .steering = 1 };
    const suffix = try boundary.project(arena.allocator(), interrupted);
    try std.testing.expectEqual(@as(usize, 0), suffix.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 0), suffix.steering.len);
}

test "interrupted execution preserves steering after a completed call group" {
    const alloc = std.testing.allocator;
    const guidance = try steeringMessage(alloc, "Keep the output concise.");
    defer alloc.free(guidance);
    const parent_guidance = try parentSteeringMessage(alloc, "Check the result.");
    defer alloc.free(parent_guidance);
    const reminder = try types.hostReminderText(alloc, "The workspace changed.");
    defer alloc.free(reminder);
    const call = toolCall("completed", "read_file", "{\"path\":\"first.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "Reading the file.", .tool_calls = &.{call} },
        .{ .role = .tool, .content = "file contents", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        .{ .role = .user, .content = "approved feedback", .tool_call_id = call.id, .permission_feedback = true },
        .{ .role = .user, .content = "ordinary model context", .context_origin = .user_turn },
        .{ .role = .user, .content = guidance },
        .{ .role = .user, .content = "Retain the original constraint.", .restored_steering = true },
        .{ .role = .user, .content = reminder, .host_continuation = true, .host_reminder = .{ .kind = .project_context, .id = "workspace-change" } },
        .{ .role = .user, .content = "ephemeral continuation", .host_continuation = true },
        .{ .role = .assistant, .content = "Applying the updates." },
        .{ .role = .user, .content = parent_guidance },
    };

    const memory = try buildInterruptedExecutionMemory(alloc, &messages, null);
    defer types.freeExecutionMemory(alloc, memory);

    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    try std.testing.expectEqualStrings("Reading the file.", memory.tool_steps[0].assistant.?);
    const result = memory.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 1), result.permission_feedback.len);
    try std.testing.expectEqualStrings("approved feedback", result.permission_feedback[0]);
    try std.testing.expectEqual(@as(usize, 4), memory.steering.len);
    try std.testing.expectEqualStrings("Keep the output concise.", memory.steering[0].text);
    try std.testing.expectEqualStrings("Retain the original constraint.", memory.steering[1].text);
    try std.testing.expectEqualStrings(reminder, memory.steering[2].text);
    try std.testing.expectEqual(types.HostReminderKind.project_context, memory.steering[2].host_reminder.?.kind);
    try std.testing.expectEqualStrings("workspace-change", memory.steering[2].host_reminder.?.id);
    try std.testing.expectEqualStrings("Check the result.", memory.steering[3].text);
    try std.testing.expectEqual(types.SteeringDeliveryForm.parent_agent, memory.steering[3].delivery);
    try std.testing.expectEqualStrings("Applying the updates.", memory.steering[3].assistant_prefix.?);
    for (memory.steering, 0..) |entry, index| {
        try std.testing.expectEqual(@as(usize, 1), entry.after_tool_step_count);
        if (index < 3) try std.testing.expect(entry.assistant_prefix == null);
        if (index != 2) try std.testing.expect(entry.host_reminder == null);
    }
}

test "interrupted execution preserves steering after a partially completed call group" {
    const alloc = std.testing.allocator;
    const guidance = try steeringMessage(alloc, "Use the completed result.");
    defer alloc.free(guidance);
    const calls = [_]ToolCall{
        toolCall("completed", "read_file", "{\"path\":\"first.txt\"}"),
        toolCall("active", "read_file", "{\"path\":\"second.txt\"}"),
        toolCall("pending", "read_file", "{\"path\":\"third.txt\"}"),
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "Reading the files.", .tool_calls = &calls },
        .{ .role = .tool, .content = "completed result", .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success },
        .{ .role = .tool, .content = "active result", .tool_call_id = calls[1].id, .tool_name = calls[1].name, .tool_result_status = .success },
        .{ .role = .user, .content = "completed feedback", .tool_call_id = calls[0].id, .permission_feedback = true },
        .{ .role = .user, .content = guidance },
        .{ .role = .user, .content = "active feedback", .tool_call_id = calls[1].id, .permission_feedback = true },
        .{ .role = .user, .content = "Keep the original scope.", .restored_steering = true },
        .{ .role = .user, .content = "pending feedback", .tool_call_id = calls[2].id, .permission_feedback = true },
        .{ .role = .user, .content = "unknown feedback", .tool_call_id = "unknown", .permission_feedback = true },
        .{ .role = .user, .content = "unscoped feedback", .permission_feedback = true },
        .{ .role = .user, .content = "ordinary model context" },
    };

    const memory = try buildInterruptedExecutionMemory(alloc, &messages, calls[1]);
    defer types.freeExecutionMemory(alloc, memory);

    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const step = memory.tool_steps[0];
    try std.testing.expectEqualStrings("Reading the files.", step.assistant.?);
    try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
    try std.testing.expectEqualStrings(calls[0].id, step.tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
    try std.testing.expectEqualStrings(calls[0].id, step.tool_results[0].tool_call_id);
    try std.testing.expectEqualStrings("completed result", step.tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 2), step.tool_results[0].permission_feedback.len);
    try std.testing.expectEqualStrings("completed feedback", step.tool_results[0].permission_feedback[0]);
    try std.testing.expectEqualStrings("unscoped feedback", step.tool_results[0].permission_feedback[1]);
    try std.testing.expectEqual(@as(usize, 2), memory.steering.len);
    try std.testing.expectEqualStrings("Use the completed result.", memory.steering[0].text);
    try std.testing.expectEqualStrings("Keep the original scope.", memory.steering[1].text);
    for (memory.steering) |entry| {
        try std.testing.expectEqual(@as(usize, 1), entry.after_tool_step_count);
        try std.testing.expect(entry.assistant_prefix == null);
        try std.testing.expect(entry.host_reminder == null);
    }
}

test "interrupted execution preserves steering and host reminders with no completed calls" {
    const alloc = std.testing.allocator;
    const guidance = try steeringMessage(alloc, "Stop reading and use this update.");
    defer alloc.free(guidance);
    const reminder = try types.hostReminderText(alloc, "The permission mode changed.");
    defer alloc.free(reminder);
    const completed_call = toolCall("earlier", "read_file", "{\"path\":\"earlier.txt\"}");
    const call = toolCall("pending", "read_file", "{\"path\":\"pending.txt\"}");
    const prefix = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{completed_call} },
        .{ .role = .tool, .content = "earlier result", .tool_call_id = completed_call.id, .tool_name = completed_call.name, .tool_result_status = .success },
    };
    const user_tail = [_]ChatMessage{
        .{ .role = .user, .content = "cancelled feedback", .tool_call_id = call.id, .permission_feedback = true },
        .{ .role = .user, .content = "orphan feedback", .permission_feedback = true },
        .{ .role = .user, .content = guidance },
        .{ .role = .user, .content = reminder, .host_continuation = true, .host_reminder = .{ .kind = .setting_change, .id = "permission-change" } },
        .{ .role = .user, .content = "", .restored_steering = true },
        .{ .role = .user, .content = "ordinary model context", .context_origin = .user_turn },
        .{ .role = .user, .content = "ephemeral continuation", .host_continuation = true },
        .{ .role = .assistant, .content = "Acknowledging the interruption." },
        .{ .role = .user, .content = "Keep this final constraint.", .restored_steering = true },
    };
    const pending_messages = prefix ++ [_]ChatMessage{
        .{ .role = .assistant, .content = "Starting the pending read.", .tool_calls = &.{call} },
    } ++ user_tail;
    const active_messages = prefix ++ [_]ChatMessage{
        .{ .role = .assistant, .content = "Starting the active read.", .tool_calls = &.{call} },
        .{ .role = .tool, .content = "active result", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
    } ++ user_tail;
    const cases = [_]struct { messages: []const ChatMessage, active: ?ToolCall }{
        .{ .messages = &pending_messages, .active = null },
        .{ .messages = &pending_messages, .active = call },
        .{ .messages = &active_messages, .active = call },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |keep_prefix| {
            const messages = case.messages[if (keep_prefix) 0 else prefix.len..];
            const memory = try buildInterruptedExecutionMemory(alloc, messages, case.active);
            defer types.freeExecutionMemory(alloc, memory);

            const retained_steps: usize = if (keep_prefix) 1 else 0;
            try std.testing.expectEqual(retained_steps, memory.tool_steps.len);
            if (keep_prefix) {
                try std.testing.expectEqualStrings(completed_call.id, memory.tool_steps[0].tool_calls[0].id);
                try std.testing.expectEqual(@as(usize, 0), memory.tool_steps[0].tool_results[0].permission_feedback.len);
            }
            try std.testing.expectEqual(@as(usize, 4), memory.steering.len);
            try std.testing.expectEqualStrings("Stop reading and use this update.", memory.steering[0].text);
            try std.testing.expectEqualStrings(reminder, memory.steering[1].text);
            try std.testing.expectEqual(types.HostReminderKind.setting_change, memory.steering[1].host_reminder.?.kind);
            try std.testing.expectEqualStrings("permission-change", memory.steering[1].host_reminder.?.id);
            try std.testing.expectEqualStrings("", memory.steering[2].text);
            try std.testing.expectEqualStrings("Keep this final constraint.", memory.steering[3].text);
            try std.testing.expectEqualStrings("Acknowledging the interruption.", memory.steering[3].assistant_prefix.?);
            for (memory.steering, 0..) |entry, index| {
                try std.testing.expectEqual(retained_steps, entry.after_tool_step_count);
                if (index < 3) try std.testing.expect(entry.assistant_prefix == null);
                if (index != 1) try std.testing.expect(entry.host_reminder == null);
            }
        }
    }
}

fn hasToolResultForCall(
    result_messages: []const ChatMessage,
    call_id: []const u8,
) bool {
    for (result_messages) |result| {
        if (result.tool_call_id) |result_call_id| {
            if (std.mem.eql(u8, result_call_id, call_id)) return true;
        }
    }
    return false;
}

/// Copies only the final model projection and retained metadata. When
/// `output_handle != null` and `preview` is embedded verbatim in `model_output`,
/// `memory.preview` aliases that subslice instead of storing a second copy.
/// Raw tool, sanitization and storage buffers remain with the caller's scratch
/// scope.
pub fn dupePreparedResult(alloc: Allocator, prepared: result_store.PreparedResult) Allocator.Error!result_store.PreparedResult {
    const model_output = try mem_utils.dupe(alloc, prepared.model_output);
    errdefer mem_utils.free(alloc, model_output);
    var memory_source = prepared.memory;
    var aliased_preview: ?[]const u8 = null;
    if (memory_source.output_handle != null) {
        if (memory_source.preview) |preview| {
            if (preview.len > 0) {
                if (std.mem.find(u8, model_output, preview)) |start| {
                    aliased_preview = model_output[start .. start + preview.len];
                    memory_source.preview = null;
                }
            }
        }
    }
    var memory = try types.dupeToolResultMemory(alloc, memory_source);
    if (aliased_preview) |preview| memory.preview = preview;
    return .{
        .model_output = model_output,
        .memory = memory,
    };
}

fn freePreparedResult(alloc: Allocator, prepared: result_store.PreparedResult) void {
    var memory = prepared.memory;
    if (memory.preview) |preview| {
        const base = @intFromPtr(prepared.model_output.ptr);
        const end = base + prepared.model_output.len;
        const ptr = @intFromPtr(preview.ptr);
        if (preview.len > 0 and ptr >= base and ptr + preview.len <= end) {
            memory.preview = null;
        }
    }
    types.freeToolResultMemory(alloc, memory);
    mem_utils.free(alloc, prepared.model_output);
}

pub fn prepareToolExecutionOutput(
    arena: Allocator,
    config: Config,
    tool_call: ToolCall,
    execution: runtime_tool_contracts.ToolExecutionResult,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    if (execution.status == .success and std.mem.eql(u8, tool_call.name, "read_file")) {
        if (execution.tool_result_memory) |memory| {
            if (memory.partial_read_paths != null) {
                // Query retrieval already bounds whole spans. A second byte cap
                // would corrupt JSON or hide spans whose reads were recorded.
                const full = try tool_result_limits.prepareSanitizedOutput(arena, execution.model_output);
                return .{
                    .model_output = full,
                    .memory = .{
                        .output_bytes = execution.model_output.len,
                        .stored_output_bytes = full.len,
                        .model_view_covers_full_file = false,
                    },
                };
            }
        }
    }
    if (execution.model_content_kind != .complete_skill or execution.status != .success) {
        return prepareCapturedToolModelOutput(arena, config, tool_call, execution.model_output, capture);
    }
    if (capture != null) return error.InvalidSkillContentResult;
    const full = try tool_result_limits.prepareSanitizedOutput(arena, execution.model_output);
    errdefer mem_utils.free(arena, full);
    if (full.len > config.max_tool_result_bytes) return error.SkillContentLimitExceeded;
    var prepared = try prepareCapturedToolModelOutput(arena, config, tool_call, full, null);
    mem_utils.free(arena, prepared.model_output);
    prepared.model_output = full;
    prepared.memory.truncated = false;
    return prepared;
}

pub fn prepareToolModelOutput(
    arena: Allocator,
    config: Config,
    tool_call: ToolCall,
    raw_output: []const u8,
) !result_store.PreparedResult {
    return prepareCapturedToolModelOutput(
        arena,
        config,
        tool_call,
        raw_output,
        null,
    );
}

pub fn prepareCapturedToolModelOutput(
    arena: Allocator,
    config: Config,
    tool_call: ToolCall,
    raw_output: []const u8,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    var prepared = try prepareCapturedToolModelOutputInner(arena, config, tool_call, raw_output, capture);
    if (tool_call.native) |native| prepared.memory.native = .{ .kind = native.kind };
    return prepared;
}

fn prepareCapturedToolModelOutputInner(
    arena: Allocator,
    config: Config,
    tool_call: ToolCall,
    raw_output: []const u8,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    if (std.mem.eql(u8, tool_call.name, "read_tool_result")) {
        const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
            arena,
            tool_call.name,
            raw_output,
            config.max_tool_result_bytes,
        );
        errdefer mem_utils.free(arena, prepared.model_output);
        var memory: types.ToolResultMemory = .{
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        };
        if (prepared.truncated and
            (config.session_child_capability != null or config.tool_result_dir != null))
        {
            const complete_output = try text_utils.sanitizeModelText(arena, raw_output);
            defer if (complete_output.ptr != raw_output.ptr) mem_utils.free(arena, complete_output);
            memory.output_handle = if (config.session_child_capability) |capability|
                try result_store.storeLargeResultManaged(arena, capability, tool_call.id, tool_call.name, complete_output)
            else
                try result_store.storeLargeResult(arena, config.tool_result_dir.?, tool_call.id, tool_call.name, complete_output);
            memory.stored_output_bytes = complete_output.len;
        }
        return .{
            .model_output = prepared.model_output,
            .memory = memory,
        };
    }
    const required_command_replay = if (capture) |candidate|
        candidate.policy() == .required
    else
        false;
    if (!required_command_replay and
        (config.session_child_capability != null or config.tool_result_dir != null))
    {
        const sanitized_output = try tool_result_limits.prepareSanitizedOutput(
            arena,
            raw_output,
        );
        if (config.session_child_capability != null) {
            return result_store.prepareManaged(
                arena,
                config.session_child_capability,
                tool_call.id,
                tool_call.name,
                raw_output.len,
                sanitized_output,
                config.max_tool_result_bytes,
            );
        }
        return result_store.prepare(
            arena,
            config.tool_result_dir,
            tool_call.id,
            tool_call.name,
            raw_output.len,
            sanitized_output,
            config.max_tool_result_bytes,
        );
    }
    const model_output_budget = if (required_command_replay)
        config.max_tool_result_bytes -| command_replay_store.model_handle_notice_reserve_bytes
    else
        config.max_tool_result_bytes;
    const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
        arena,
        tool_call.name,
        raw_output,
        model_output_budget,
    );
    return .{
        .model_output = prepared.model_output,
        .memory = .{
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        },
    };
}

pub fn retainToolImages(arena: Allocator, config: Config, call: ToolCall, prepared: *result_store.PreparedResult) !void {
    const memory = &prepared.memory;
    if (memory.tool_images.len == 0 or memory.tool_image_handle != null) return;
    const capability = config.session_child_capability orelse return;
    const handle = result_store.storeToolImages(arena, capability, call.id, call.name, memory.tool_images) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        otel.log(.err, "session", config.telemetry_ctx, "tool images remain inline because artifact storage failed call_id={s} err={s}", .{ call.id, @errorName(err) });
        return;
    };
    memory.tool_image_handle = handle;
    const notice = try std.fmt.allocPrint(arena, "Saved images: {s}. Use read_tool_result with this handle to load them again.\n", .{handle});
    const limit = config.max_tool_result_bytes -| notice.len;
    const keep = @import("../../config/context_limits.zig").utf8PrefixLength(prepared.model_output, limit);
    if (keep < prepared.model_output.len) memory.truncated = true;
    prepared.model_output = try std.mem.concat(arena, u8, &.{ notice, prepared.model_output[0..keep] });
}

pub fn materializeToolImages(arena: Allocator, config: Config, messages: []const ChatMessage) ![]const ChatMessage {
    const needed = for (messages) |message| {
        if (message.tool_result_memory) |memory| if (memory.tool_images.len == 0 and memory.tool_image_handle != null) break true;
    } else false;
    if (!needed) return messages;
    const materialized = try arena.dupe(ChatMessage, messages);
    for (materialized) |*message| {
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len > 0) continue;
            const handle = memory.tool_image_handle orelse continue;
            if (config.session_child_capability) |capability| {
                memory.tool_images = result_store.loadToolImages(arena, capability, handle) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    otel.log(.err, "session", config.telemetry_ctx, "stored tool image unavailable err={s}", .{@errorName(err)});
                    const notice = try std.fmt.allocPrint(arena, "[Stored tool image unavailable: {s}]\n", .{@errorName(err)});
                    message.content = try prependImageNotice(arena, notice, message.content orelse "", config.max_tool_result_bytes);
                    continue;
                };
            } else {
                message.content = try prependImageNotice(arena, "[Stored tool image is unavailable in this session.]\n", message.content orelse "", config.max_tool_result_bytes);
            }
        }
    }
    return materialized;
}

fn prependImageNotice(alloc: Allocator, notice: []const u8, content: []const u8, limit: usize) Allocator.Error![]u8 {
    const keep = @import("../../config/context_limits.zig").utf8PrefixLength(content, limit -| notice.len);
    return std.mem.concat(alloc, u8, &.{ notice[0..@min(notice.len, limit)], content[0..keep] });
}

pub fn applyToolResultMemory(
    prepared: *types.ToolResultMemory,
    source: ?types.ToolResultMemory,
) void {
    const source_memory = source orelse return;
    prepared.review_feedback = source_memory.review_feedback;
    prepared.native = source_memory.native orelse prepared.native;
    prepared.tool_images = source_memory.tool_images;
    prepared.tool_image_handle = source_memory.tool_image_handle;
    prepared.command_output_replay = source_memory.command_output_replay;
    prepared.command_process_presentation = source_memory.command_process_presentation;
    prepared.terminal_action_presentation = source_memory.terminal_action_presentation;
    prepared.code_result = source_memory.code_result;
    prepared.partial_read_paths = source_memory.partial_read_paths;
    if (source_memory.partial_read_paths != null) {
        prepared.model_view_covers_full_file = false;
        return;
    }
    const source_covers_full_file =
        source_memory.model_view_covers_full_file orelse return;
    prepared.model_view_covers_full_file =
        source_covers_full_file and
        !source_memory.truncated and
        source_memory.output_handle == null and
        !prepared.truncated;
}

/// Finalizes tentative command capture after bounded model output is prepared.
/// Required native exec always retains one authoritative replay and publishes
/// its handle; legacy exact round trips keep the existing discard optimization.
pub fn finalizeCommandReplay(
    arena: Allocator,
    tool_call: ToolCall,
    prepared: *result_store.PreparedResult,
    session_child_capability: ?*session_child_store.SessionChildCapability,
    capture: ?*command_replay_store.Capture,
) !void {
    const candidate = capture orelse return;
    if (!candidate.hasOutput()) {
        candidate.discard(arena);
        return;
    }
    if (candidate.policy() == .required) {
        const descriptor = (try candidate.retainRequired(arena)) orelse return;
        prepared.memory.command_output_replay = .{ .available = descriptor };
        prepared.model_output = try command_replay_store.appendModelHandleNotice(
            arena,
            prepared.model_output,
            descriptor.handle,
        );
        prepared.memory.stored_output_bytes = prepared.model_output.len;
        return;
    }
    var captured = candidate.canonicalizeForComparison(arena) catch |err| {
        otel.log(
            .err,
            "session",
            .{},
            "command replay comparison unavailable call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    } orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer captured.deinit(arena);

    const source = selectedCommandSource(
        arena,
        prepared.*,
        session_child_capability,
        candidate.comparisonLimit(),
    ) catch |err| {
        otel.log(
            .err,
            "session",
            .{},
            "command replay source comparison failed call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    } orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer mem_utils.free(arena, source);
    var ordinary = (command_output_content.canonicalizeForegroundResult(
        arena,
        source,
    ) catch |err| {
        otel.log(
            .err,
            "session",
            .{},
            "command replay envelope comparison failed call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    }) orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer ordinary.deinit(arena);

    if (command_output_content.eql(captured, ordinary)) {
        candidate.discard(arena);
        return;
    }
    retainCommandReplay(arena, candidate, &prepared.memory);
}

fn selectedCommandSource(
    arena: Allocator,
    prepared: result_store.PreparedResult,
    session_child_capability: ?*session_child_store.SessionChildCapability,
    comparison_limit: usize,
) !?[]u8 {
    const source_limit = std.math.add(
        usize,
        comparison_limit,
        command_output_content.max_foreground_result_envelope_bytes,
    ) catch return null;
    if (prepared.memory.output_handle) |handle| {
        const capability = session_child_capability orelse return null;
        var reader = try result_store.openReaderManaged(arena, capability, handle);
        defer reader.deinit();
        if (reader.size != prepared.memory.stored_output_bytes or
            reader.size > source_limit) return null;

        const source = try arena.alloc(u8, reader.size);
        errdefer mem_utils.free(arena, source);
        var offset: usize = 0;
        while (offset < source.len) {
            const page_len = @min(source.len - offset, 4 * 1024);
            const page = try reader.readPage(arena, offset, page_len);
            defer mem_utils.free(arena, page);
            if (page.len != page_len) return error.UnexpectedEndOfResult;
            @memcpy(source[offset..][0..page.len], page);
            offset += page.len;
        }
        return source;
    }
    if (prepared.model_output.len > source_limit) return null;
    return try mem_utils.dupe(arena, prepared.model_output);
}

fn retainCommandReplay(
    arena: Allocator,
    candidate: *command_replay_store.Capture,
    memory: *types.ToolResultMemory,
) void {
    memory.command_output_replay = candidate.retain(arena);
}

pub fn captureCommittedFilePresentation(
    alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !types.CommittedFilePresentation {
    const path = try mem_utils.dupe(alloc, handoff.preview.path);
    errdefer mem_utils.free(alloc, path);
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, handoff.preview.lines.len);
    errdefer mem_utils.free(alloc, lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| mem_utils.free(alloc, @constCast(line.text));
    }
    for (handoff.preview.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = switch (line.op) {
                .context => .context,
                .addition => .addition,
                .deletion => .deletion,
                .elision => .elision,
                .notice => .notice,
            },
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try mem_utils.dupe(alloc, line.text),
        };
        copied_lines += 1;
    }
    const full_view = handoff.full_view;
    const previous_content = if (full_view != null) if (handoff.tracker.previous_content) |content|
        try mem_utils.dupe(alloc, content)
    else
        null else null;
    errdefer if (previous_content) |content| mem_utils.free(alloc, content);
    const after_content = if (full_view) |full|
        try mem_utils.dupe(alloc, full.after_content)
    else
        null;
    errdefer if (after_content) |content| mem_utils.free(alloc, content);
    const lifecycle_id: ?types.ToolLifecycleId = if (full_view) |full| .{
        .turn_id = full.lifecycle_id.turn_id,
        .call_id = try mem_utils.dupe(alloc, full.lifecycle_id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
    return .{
        .path = path,
        .kind = switch (handoff.tracker.kind) {
            .write => .added,
            .edit => .edited,
        },
        .lines = lines,
        .additions = handoff.preview.additions,
        .deletions = handoff.preview.deletions,
        .truncated = handoff.preview.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
    };
}

fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}

test "exact command sources delete replay and missing handles retain it" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 46, &capability);
    capture.appendAccepted(arena, .stdout, "o");
    capture.appendAccepted(arena, .stdout, "n");
    capture.appendAccepted(arena, .stdout, "e");
    capture.appendAccepted(arena, .stdout, "\n");
    capture.seal(arena);
    var before = try capability.iterate(alloc, .command_artifacts);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 1), before.names.len);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\none\n</stdout>\n",
        .memory = .{
            .output_bytes = 42,
            .stored_output_bytes = 42,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_exact", "run_command", "{}"),
        &prepared,
        &capability,
        capture,
    );

    try std.testing.expect(prepared.memory.command_output_replay == null);
    var after = try capability.iterate(alloc, .command_artifacts);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.names.len);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(arena);
    try body.appendNTimes(arena, 'x', 80 * 1024);
    const stored_source = try std.fmt.allocPrint(
        arena,
        "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
        .{body.items},
    );
    const stored_capture = try command_replay_store.Capture.create(
        arena,
        1024,
        &capability,
    );
    stored_capture.setComparisonLimit(body.items.len);
    stored_capture.appendAccepted(arena, .stdout, body.items);
    stored_capture.seal(arena);
    var stored_prepared = try prepareCapturedToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .session_child_capability = &capability,
        },
        toolCall("command_stored_exact", "run_command", "{}"),
        stored_source,
        stored_capture,
    );
    try std.testing.expect(stored_prepared.memory.output_handle != null);
    try finalizeCommandReplay(
        arena,
        toolCall("command_stored_exact", "run_command", "{}"),
        &stored_prepared,
        &capability,
        stored_capture,
    );
    try std.testing.expect(stored_prepared.memory.command_output_replay == null);
    var after_stored = try capability.iterate(alloc, .command_artifacts);
    defer after_stored.deinit();
    try std.testing.expectEqual(@as(usize, 0), after_stored.names.len);

    const TransformCase = struct {
        raw: []const u8,
        projected: []const u8,
    };
    const transform_cases = [_]TransformCase{
        .{ .raw = "\x00\n", .projected = "\\x00" },
        .{ .raw = "\xff\n", .projected = "\\xff" },
        .{ .raw = "\xc2\x80\n", .projected = "\\u{0080}" },
        .{ .raw = "\x1b[31mred\x1b[0m\n", .projected = "red" },
        .{ .raw = "old\rnew\n", .projected = "new" },
    };
    for (transform_cases) |case| {
        const transformed_capture = try command_replay_store.Capture.create(
            arena,
            256,
            &capability,
        );
        transformed_capture.appendAccepted(arena, .stdout, case.raw);
        transformed_capture.seal(arena);
        const projected_source = try std.fmt.allocPrint(
            arena,
            "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
            .{case.projected},
        );
        var transformed_prepared = result_store.PreparedResult{
            .model_output = projected_source,
            .memory = .{
                .output_bytes = projected_source.len,
                .stored_output_bytes = projected_source.len,
            },
        };
        try finalizeCommandReplay(
            arena,
            toolCall("command_transformed", "run_command", "{}"),
            &transformed_prepared,
            &capability,
            transformed_capture,
        );
        const transformed_replay = transformed_prepared.memory.command_output_replay orelse
            return error.TestExpectedReplay;
        switch (transformed_replay) {
            .available => {},
            .unavailable => return error.TestExpectedReplay,
        }
    }

    var before_literal = try capability.iterate(alloc, .command_artifacts);
    defer before_literal.deinit();
    const literal_capture = try command_replay_store.Capture.create(
        arena,
        1,
        &capability,
    );
    literal_capture.setComparisonLimit(256);
    literal_capture.appendAccepted(arena, .stdout, "\\x00\n");
    literal_capture.seal(arena);
    var literal_prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\n\\x00\n</stdout>\n",
        .memory = .{
            .output_bytes = 40,
            .stored_output_bytes = 40,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_literal", "run_command", "{}"),
        &literal_prepared,
        &capability,
        literal_capture,
    );
    try std.testing.expect(literal_prepared.memory.command_output_replay == null);
    var after_literal = try capability.iterate(alloc, .command_artifacts);
    defer after_literal.deinit();
    try std.testing.expectEqual(before_literal.names.len, after_literal.names.len);

    const missing_capture = try command_replay_store.Capture.create(
        arena,
        64 * 1024,
        &capability,
    );
    missing_capture.appendAccepted(arena, .stdout, "one\n");
    missing_capture.seal(arena);
    var missing_prepared = result_store.PreparedResult{
        .model_output = "stored result preview",
        .memory = .{
            .output_handle = "result-run-command-missing.txt",
            .output_bytes = 42,
            .stored_output_bytes = 42,
            .truncated = true,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_missing", "run_command", "{}"),
        &missing_prepared,
        &capability,
        missing_capture,
    );
    const retained = missing_prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    switch (retained) {
        .available => {},
        .unavailable => return error.TestExpectedReplay,
    }
    var after_missing = try capability.iterate(alloc, .command_artifacts);
    defer after_missing.deinit();
    try std.testing.expectEqual(transform_cases.len + 1, after_missing.names.len);
}

test "required terminal exec retains exact replay and publishes its handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 64 * 1024, &capability);
    capture.setPolicyBeforeCapture(.required);
    capture.appendAccepted(arena, .stdout, "one\n");
    capture.seal(arena);
    var prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\none\n</stdout>\n",
        .memory = .{
            .output_bytes = 42,
            .stored_output_bytes = 42,
        },
    };

    try finalizeCommandReplay(
        arena,
        toolCall(
            "terminal_exact",
            "terminal",
            "{\"action\":\"exec\",\"command\":\"printf one\",\"timeout_ms\":600000}",
        ),
        &prepared,
        &capability,
        capture,
    );

    const replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(std.mem.find(u8, prepared.model_output, descriptor.handle) != null);
    capture.releaseRetained(arena);
}

test "required terminal exec stores large output only as replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const body = try arena.alloc(u8, result_store.large_result_threshold_bytes + 1024);
    @memset(body, 'x');
    const raw_output = try std.fmt.allocPrint(
        arena,
        "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
        .{body},
    );
    const tool_call = toolCall(
        "terminal_large",
        "terminal",
        "{}",
    );
    const capture = try command_replay_store.Capture.create(arena, 1024, &capability);
    capture.setPolicyBeforeCapture(.required);
    try capture.appendAcceptedRequired(arena, .stdout, body);
    var prepared = try prepareCapturedToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .max_tool_result_bytes = tool_result_limits.min_configured_tool_result_bytes,
        .cancel_flag = &cancel,
        .session_child_capability = &capability,
    }, tool_call, raw_output, capture);
    try std.testing.expect(prepared.memory.output_handle == null);
    try finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        &capability,
        capture,
    );
    defer capture.releaseRetained(arena);
    try std.testing.expect(
        prepared.model_output.len <= tool_result_limits.min_configured_tool_result_bytes,
    );
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "<command_output_handle>") != null);

    var command_artifacts = try capability.iterate(alloc, .command_artifacts);
    defer command_artifacts.deinit();
    try std.testing.expectEqual(@as(usize, 1), command_artifacts.names.len);
    var tool_results = try capability.iterate(alloc, .tool_results);
    defer tool_results.deinit();
    try std.testing.expectEqual(@as(usize, 0), tool_results.names.len);
}

test "retained tool preparation survives scratch teardown and retrieves complete output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    var scratch_live = true;
    defer if (scratch_live) scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw = try scratch.dupe(u8, "RETAINED_TOOL_TOKEN=abcdefgh\n" ++ "x" ** 32768);
    var prepared = try prepareToolModelOutput(scratch, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .tool_result_dir = dir,
    }, toolCall("scratch-result", "read_file", "{}"), raw);
    const images = try scratch.alloc(types.ToolImage, 1);
    images[0] = .{ .data = try scratch.dupe(u8, "aW1hZ2U="), .mime_type = try scratch.dupe(u8, "image/png") };
    applyToolResultMemory(&prepared.memory, .{
        .tool_images = images,
        .tool_image_handle = try scratch.dupe(u8, "image-result-scratch"),
        .command_output_replay = .{ .available = .{ .handle = try scratch.dupe(u8, "cmd-replay-scratch"), .framed_bytes = 42 } },
        .code_result = try scratch.dupe(u8, "{\"retained\":true}"),
    });
    const retained = try dupePreparedResult(alloc, prepared);
    defer freePreparedResult(alloc, retained);
    scratch_state.deinit();
    scratch_live = false;

    try std.testing.expect(retained.memory.truncated);
    try std.testing.expect(retained.model_output.len < raw.len);
    try std.testing.expect(retained.model_output.len <= result_store.preview_bytes + 512);
    try std.testing.expect(std.mem.startsWith(u8, retained.model_output, "<tool_result_preview handle=\""));
    try std.testing.expect(std.mem.endsWith(u8, retained.model_output, "\n</tool_result_preview>"));
    if (retained.memory.preview) |preview| {
        const base = @intFromPtr(retained.model_output.ptr);
        const ptr = @intFromPtr(preview.ptr);
        try std.testing.expect(ptr >= base and ptr + preview.len <= base + retained.model_output.len);
        try std.testing.expectEqualStrings(preview, retained.model_output[ptr - base .. ptr - base + preview.len]);
    }
    try std.testing.expectEqualStrings("aW1hZ2U=", retained.memory.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", retained.memory.tool_images[0].mime_type);
    try std.testing.expectEqualStrings("image-result-scratch", retained.memory.tool_image_handle.?);
    try std.testing.expectEqualStrings("cmd-replay-scratch", retained.memory.command_output_replay.?.available.handle);
    try std.testing.expectEqualStrings("{\"retained\":true}", retained.memory.code_result.?);
    const stored = try result_store.readByRange(alloc, dir, retained.memory.output_handle.?, 1, result_store.read_max_bytes);
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "RETAINED_TOOL_TOKEN=abcdefgh") != null);
    try std.testing.expectEqual(raw.len, retained.memory.stored_output_bytes);
}

test "retained tool preparation cleans partial promotion allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: Allocator) !void {
            const retained = try dupePreparedResult(alloc, .{
                .model_output = "retained output with preview embedded",
                .memory = .{
                    .output_handle = "result-handle",
                    .preview = "preview",
                    .tool_images = &.{.{ .data = @constCast("aW1hZ2U="), .mime_type = @constCast("image/png") }},
                    .code_result = "{}",
                    .partial_read_paths = &.{ "src/first.zig", "src/second.zig" },
                },
            });
            defer freePreparedResult(alloc, retained);
            const aliased = retained.memory.preview.?;
            const base = @intFromPtr(retained.model_output.ptr);
            const ptr = @intFromPtr(aliased.ptr);
            try std.testing.expect(ptr >= base and ptr + aliased.len <= base + retained.model_output.len);
            try std.testing.expectEqualStrings("preview", aliased);

            const distinct = try dupePreparedResult(alloc, .{
                .model_output = "retained output",
                .memory = .{
                    .output_handle = "result-handle",
                    .preview = "separate-preview",
                    .tool_images = &.{.{ .data = @constCast("aW1hZ2U="), .mime_type = @constCast("image/png") }},
                    .code_result = "{}",
                    .partial_read_paths = &.{ "src/first.zig", "src/second.zig" },
                },
            });
            defer freePreparedResult(alloc, distinct);
            try std.testing.expectEqualStrings("separate-preview", distinct.memory.preview.?);
        }
    }.check, .{});
}

test "saved preparation stores complete output verbatim with and without cap loss" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private_dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true });
    defer private_dir.close(io_mod.getIo());
    try private_dir.setPermissions(io_mod.getIo(), io_mod.private_dir_permissions);
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, result_dir, .tool_results, .read_only);
    defer capability.deinit();
    for ([_][]const u8{ "AI_GATEWAY_API_KEY=abcdefghijklmnop", "MY_UNIT_TOKEN=abcdefgh" ** 47 }) |raw| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var cancel = std.atomic.Value(bool).init(false);
        const prepared = try prepareToolModelOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .max_tool_result_bytes = tool_result_limits.min_configured_tool_result_bytes,
            .cancel_flag = &cancel,
            .tool_result_dir = result_dir,
        }, toolCall("call_saved_output", "read_file", "{}"), raw);
        const handle = prepared.memory.output_handle orelse return error.TestExpectedStoredResult;
        const truncated = raw.len > tool_result_limits.min_configured_tool_result_bytes;
        try std.testing.expectEqual(truncated, prepared.memory.truncated);
        if (!truncated) {
            try std.testing.expectEqualStrings(raw, prepared.memory.preview.?);
            try std.testing.expectEqualStrings(raw, prepared.model_output);
        }
        const stored = try result_store.readForReplayManaged(arena, &capability, handle, raw.len);
        try std.testing.expectEqualStrings(raw, stored);
    }
}

test "no-save preparation preserves capped output verbatim without a result handle" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw = "MY_UNIT_TOKEN=abcdefgh" ** 47;

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .max_tool_result_bytes = tool_result_limits.min_configured_tool_result_bytes,
            .cancel_flag = &cancel,
        },
        toolCall("call_no_save_output", "read_file", "{}"),
        raw,
    );

    try std.testing.expect(prepared.memory.output_handle == null);
    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "MY_UNIT_TOKEN=abcdefgh") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
}

test "saved read_tool_result preparation preserves exact secret-like output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw =
        "<command_output_query handle=\"fixture.bin\">\n" ++
        "query: \"TOOL_DATA_TOKEN=\"\n" ++
        "[stdout]\nTOOL_DATA_TOKEN=0123456789abcdef01234567\n[/stdout]\n" ++
        "</command_output_query>";

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
            .cancel_flag = &cancel,
            .tool_result_dir = result_dir,
        },
        toolCall("read_exact_output", "read_tool_result", "{}"),
        raw,
    );

    try std.testing.expectEqualStrings(raw, prepared.model_output);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
    try std.testing.expect(!prepared.memory.truncated);
    try std.testing.expect(prepared.memory.output_handle == null);
}

test "retrieved output remains backed across the inline cap" {
    try test_tier.requireSlow();
    const compaction = @import("context_compaction.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const stores = [_]enum { legacy, managed, unavailable }{ .legacy, .managed, .unavailable };
    const cases = [_]struct { cap: usize, bytes: usize }{
        .{ .cap = 65536, .bytes = 65536 },
        .{ .cap = 65536, .bytes = 65537 },
        .{ .cap = 65536, .bytes = 65689 },
        .{ .cap = 1024, .bytes = 1025 },
    };
    for (stores) |storage| for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const raw = try arena.alloc(u8, case.bytes);
        @memset(raw, 'x');
        const head = "PROBE_TOKEN=0123456789abcdef\n";
        const tail = "\nRETRIEVAL_COMPLETE_TAIL";
        @memcpy(raw[0..head.len], head);
        @memcpy(raw[raw.len - tail.len ..], tail);
        const prepared = try prepareToolModelOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .max_tool_result_bytes = case.cap,
            .tool_result_dir = if (storage == .legacy) dir else null,
            .session_child_capability = if (storage == .managed) &capability else null,
        }, toolCall("retrieval-cap", "read_tool_result", "{}"), raw);
        try std.testing.expectEqual(case.bytes > case.cap, prepared.memory.truncated);
        try std.testing.expectEqual(@min(case.bytes, case.cap), prepared.model_output.len);
        try std.testing.expect(std.mem.startsWith(u8, prepared.model_output, head));
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
        var messages = [_]ChatMessage{.{ .role = .tool, .tool_call_id = "retrieval-cap", .tool_name = "read_tool_result", .content = prepared.model_output, .tool_result_memory = prepared.memory }};
        if (case.bytes > case.cap and storage != .unavailable) {
            const handle = prepared.memory.output_handle orelse return error.TestExpectedStoredRetrieval;
            try std.testing.expectEqual(case.bytes, prepared.memory.stored_output_bytes);
            const stored = try result_store.readForReplayManaged(arena, &capability, handle, case.bytes);
            try std.testing.expectEqualStrings(raw, stored);
            try compaction.promoteMessageResults(arena, &messages, .{ .managed = &capability }, 0);
            try std.testing.expectEqualStrings(handle, messages[0].tool_result_memory.?.output_handle.?);
        } else {
            try std.testing.expect(prepared.memory.output_handle == null);
            if (case.bytes > case.cap) {
                try std.testing.expectError(error.IncompleteCompactionResult, compaction.promoteMessageResults(arena, &messages, .unavailable, 0));
            } else {
                try std.testing.expectEqualStrings(raw, prepared.model_output);
            }
        }
    };
}

test "retrieved output storage failure does not publish an unbacked result" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var writable = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer writable.deinit();
    var readonly = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .read_only);
    defer readonly.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.SessionChildReadOnly, prepareToolModelOutput(alloc, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .max_tool_result_bytes = 1024,
        .session_child_capability = &readonly,
    }, toolCall("retrieval-store-error", "read_tool_result", "{}"), "x" ** 1025));
}

test "saved tool output preparation keeps builtins and dynamic tools compactable" {
    const compaction = @import("context_compaction.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var cancel = std.atomic.Value(bool).init(false);
    // Cover ordinary builtins, the retrieval special case, and dynamic names.
    for ([_][]const u8{ "read_file", "read_tool_result", "mcp_fixture_lookup" }) |name| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const raw = "COMPLETE_TOOL_BODY\n" ++ "x" ** 1025;
        const prepared = try prepareToolModelOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .max_tool_result_bytes = 1024,
            .tool_result_dir = dir,
        }, toolCall("tool-preparation", name, "{}"), raw);
        const handle = prepared.memory.output_handle orelse return error.TestExpectedStoredOutput;
        try std.testing.expectEqual(raw.len, prepared.memory.stored_output_bytes);
        var messages = [_]ChatMessage{.{ .role = .tool, .tool_call_id = "tool-preparation", .tool_name = name, .content = prepared.model_output, .tool_result_memory = prepared.memory }};
        try compaction.promoteMessageResults(arena, &messages, .{ .legacy_dir = dir }, 0);
        try std.testing.expectEqualStrings(handle, messages[0].tool_result_memory.?.output_handle.?);
        const stored = try result_store.readByRange(arena, dir, handle, 1, 16384);
        try std.testing.expect(std.mem.find(u8, stored, raw) != null);
    }
}

test "read_file query spans preserve whole JSON and partial paths through scratch teardown" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const call = toolCall("query-retained", "read_file", "{\"query\":\"find handlers\",\"path\":\"src\"}");
    for ([_]bool{ false, true }) |saved| {
        for ([_]bool{ false, true }) |with_spans| {
            var scratch_state = std.heap.ArenaAllocator.init(alloc);
            var scratch_live = true;
            defer if (scratch_live) scratch_state.deinit();
            const scratch = scratch_state.allocator();
            const paths = try scratch.alloc([]const u8, if (with_spans) 3 else 0);
            if (with_spans) {
                paths[0] = try scratch.dupe(u8, "src/first.zig");
                paths[1] = try scratch.dupe(u8, "src/second.zig");
                paths[2] = try scratch.dupe(u8, "src/first.zig");
            }
            const raw = try std.mem.concat(scratch, u8, &.{
                "{\"description\":\"",
                "d" ** 2048,
                "\",\"spans\":",
                if (with_spans)
                    "[{\"path\":\"src/first.zig\",\"start_line\":1,\"end_line\":1,\"reasons\":[],\"text\":\"first\"},{\"path\":\"src/second.zig\",\"start_line\":2,\"end_line\":2,\"reasons\":[],\"text\":\"second\"},{\"path\":\"src/first.zig\",\"start_line\":3,\"end_line\":3,\"reasons\":[],\"text\":\"third\"}]"
                else
                    "[]",
                ",\"omitted\":[],\"truncated\":false,\"usage\":{}}",
            });
            const source_memory: types.ToolResultMemory = .{
                .partial_read_paths = paths,
                .model_view_covers_full_file = true,
                .code_result = try scratch.dupe(u8, raw),
            };
            var cancel = std.atomic.Value(bool).init(false);
            var prepared = try prepareToolExecutionOutput(scratch, .{
                .system_prompt = "",
                .gateway_retry_count = 0,
                .gateway_chat_url = "",
                .agent_step_limit = 1,
                .cancel_flag = &cancel,
                .max_tool_result_bytes = 1024,
                .tool_result_dir = if (saved) result_dir else null,
            }, call, .{ .model_output = raw, .tool_result_memory = source_memory }, null);
            applyToolResultMemory(&prepared.memory, source_memory);
            try std.testing.expectEqualStrings(raw, prepared.model_output);
            const retained = try dupePreparedResult(alloc, prepared);
            defer freePreparedResult(alloc, retained);
            scratch_state.deinit();
            scratch_live = false;

            try std.testing.expect(retained.model_output.len > 1024);
            try std.testing.expect(!retained.memory.truncated);
            try std.testing.expect(retained.memory.output_handle == null);
            try std.testing.expectEqual(@as(?bool, false), retained.memory.model_view_covers_full_file);
            try std.testing.expectEqualStrings(retained.memory.code_result.?, retained.model_output);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, retained.model_output, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(usize, if (with_spans) 3 else 0), parsed.value.object.get("spans").?.array.items.len);
            const messages = [_]ChatMessage{
                .{ .role = .assistant, .tool_calls = &.{call} },
                .{ .role = .tool, .content = retained.model_output, .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success, .tool_result_memory = retained.memory },
            };
            const memory = try buildExecutionMemory(alloc, &messages);
            defer types.freeExecutionMemory(alloc, memory);
            const expected_paths: []const []const u8 = if (with_spans) &.{ "src/first.zig", "src/second.zig", "src/first.zig" } else &.{};
            try std.testing.expectEqual(expected_paths.len, memory.files.len);
            try std.testing.expectEqual(expected_paths.len, retained.memory.partial_read_paths.?.len);
            for (expected_paths, 0..) |path, index| {
                try std.testing.expectEqualStrings(path, retained.memory.partial_read_paths.?[index]);
                try std.testing.expectEqualStrings(path, memory.files[index].path);
                try std.testing.expect(!memory.files[index].model_view_covers_full_file);
                try std.testing.expect(!memory.files[index].stale);
            }
        }
    }
}

test "saved inline read retains full file evidence with its external copy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const call = toolCall("complete-read", "read_file", "{\"path\":\"small.txt\"}");
    var prepared = try prepareToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .tool_result_dir = result_dir,
    }, call, "all file contents");
    applyToolResultMemory(&prepared.memory, .{ .model_view_covers_full_file = true });
    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expectEqualStrings("all file contents", prepared.model_output);
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{
            .role = .tool,
            .content = prepared.model_output,
            .tool_call_id = call.id,
            .tool_name = call.name,
            .tool_result_status = .success,
            .tool_result_memory = prepared.memory,
        },
    };
    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 1), execution.files.len);
    try std.testing.expect(execution.files[0].model_view_covers_full_file);
}

test "common execution memory does not mark stored read previews as full" {
    const session_runtime = @import("../../session/session.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendNTimes(
        alloc,
        'x',
        result_store.large_result_threshold_bytes + 128,
    );
    var cancel_flag = std.atomic.Value(bool).init(false);
    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .tool_result_dir = result_dir,
        },
        toolCall(
            "call_large_read",
            "read_file",
            "{\"path\":\"large.txt\"}",
        ),
        raw.items,
    );
    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expect(prepared.memory.truncated);

    var calls = [_]ToolCall{.{
        .id = "call_large_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"large.txt\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = prepared.model_output,
            .tool_call_id = "call_large_read",
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = prepared.memory,
        },
    };

    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);

    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expect(execution.tool_steps[0].tool_results[0].truncated);
    try std.testing.expectEqual(@as(usize, 1), execution.files.len);
    try std.testing.expect(!execution.files[0].model_view_covers_full_file);

    const replay = try session_runtime.formatExecutionFileContext(alloc, execution.files);
    defer alloc.free(replay);
    try std.testing.expect(std.mem.find(u8, replay, "model_view=full") == null);
}

test "large result storage persists secret-bearing output verbatim in preview and on disk" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "api_key=super-secret-value" ++ "\n");
    try raw.appendNTimes(alloc, 'x', result_store.large_result_threshold_bytes + 64);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const prepared = try prepareToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        .cancel_flag = &cancel_flag,
        .tool_result_dir = dir,
    }, toolCall("call_secret_large", "run_command", "{}"), raw.items);

    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "api_key=super-secret-value") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);

    const stored = try result_store.readByRange(alloc, dir, prepared.memory.output_handle.?, 1, 512);
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "api_key=super-secret-value") != null);
    try std.testing.expect(std.mem.find(u8, stored, "[redacted]") == null);
}

test "execution memory records each steering tool boundary" {
    const alloc = std.testing.allocator;
    const first_steering = try steeringMessage(alloc, "after first");
    defer alloc.free(first_steering);
    const second_steering = try steeringMessage(alloc, "after second");
    defer alloc.free(second_steering);
    var first_calls = [_]ToolCall{.{
        .id = "call_first",
        .name = "read_file",
        .arguments_json = "{\"path\":\"first\"}",
    }};
    var second_calls = [_]ToolCall{.{
        .id = "call_second",
        .name = "read_file",
        .arguments_json = "{\"path\":\"second\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &first_calls },
        .{ .role = .tool, .content = "first result", .tool_call_id = "call_first", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = first_steering },
        .{ .role = .assistant, .tool_calls = &second_calls },
        .{ .role = .tool, .content = "second result", .tool_call_id = "call_second", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = second_steering },
    };

    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);

    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqualStrings("after first", execution.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("after second", execution.steering[1].text);
    try std.testing.expectEqual(@as(usize, 2), execution.steering[1].after_tool_step_count);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const boundary = CompactedExecutionBoundary{ .tool_steps = 1, .steering = 1 };
    const remaining = try boundary.project(arena.allocator(), execution);
    try std.testing.expectEqual(@as(usize, 1), remaining.tool_steps.len);
    try std.testing.expectEqualStrings("call_second", remaining.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), remaining.steering.len);
    try std.testing.expectEqualStrings("after second", remaining.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), remaining.steering[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 2), remaining.files.len);
    try std.testing.expect(remaining.files.ptr == execution.files.ptr);
    try std.testing.expectEqual(@as(usize, 2), execution.steering[1].after_tool_step_count);
}

test "CoT review projection rebases audit records without model suffix" {
    const alloc = std.testing.allocator;
    var agent: @import("agent.zig").Agent = .{};
    defer agent.deinit(alloc);
    const review: types.CotReview = .{
        .signals = .{ .conflict = 0.8, .overthinking = 0.1 },
        .problems = &.{.{ .type = .premature_stop, .quote = "stop", .evidence = "Continue is authorized." }},
        .original_reasoning = "Stop",
        .revised_reasoning = "Continue",
    };
    const messages = [_]ChatMessage{.{ .role = .assistant, .content = "Earlier accepted step", .standalone_response = true }};
    try agent.recordCotReview(&messages, review);
    try std.testing.expectEqual(@as(usize, 1), agent.cot_reviews.items[0].after_tool_step_count);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected = try projectCotReviews(arena.allocator(), agent.cot_reviews.items, 1);
    try std.testing.expectEqual(@as(usize, 0), projected[0].after_tool_step_count);
    try std.testing.expectEqualDeep(review, projected[0].review);
    try agent.restoreCotReviews(projected);
    try std.testing.expectEqual(@as(usize, 1), agent.cot_reviews.items.len);
    try std.testing.expectEqual(@as(usize, 0), agent.cot_reviews.items[0].after_tool_step_count);
}
