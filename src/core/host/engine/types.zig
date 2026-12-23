const std = @import("std");
const build_options = @import("build_options");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const core_types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const i18n = @import("../../i18n/i18n.zig");
const orchestration = @import("orchestration.zig");
const turn_evidence = @import("../../agent/turn_evidence.zig");

const Allocator = std.mem.Allocator;
const writeJsonStr = jsonrpc.writeJsonStr;

pub const MessageIdBuffer = [32]u8;

pub fn generateMessageId(storage: *MessageIdBuffer) []const u8 {
    var random_bytes: [16]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    storage.* = std.fmt.bytesToHex(random_bytes, .lower);
    return storage;
}

pub const protocol_version: u32 = 1;

pub fn writeModelRecoveryInfoUpdate(
    writer: *std.Io.Writer,
    locale: i18n.Locale,
    status: ?core_types.RouteRecoveryStatus,
    durable: bool,
) !void {
    try writer.writeAll("{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"reirin\":{\"modelResponseRecovery\":");
    const recovery = status orelse {
        try writer.writeAll("null}}}");
        return;
    };
    try writer.writeAll("{\"state\":");
    try writeJsonStr(
        if (recovery.isRecovered())
            "recovered"
        else if (recovery.kind == .terminal_provider_error)
            // Match the CLI JSON contract: a genuine lifecycle pause
            // (action == .paused) is resumable; a terminal stop is not.
            if (recovery.action == .paused) "paused" else "failed"
        else
            "active",
        writer,
    );
    try writer.writeAll(",\"kind\":");
    try writeJsonStr(@tagName(recovery.kind), writer);
    if (recovery.cause) |cause| {
        try writer.writeAll(",\"cause\":");
        try writeJsonStr(@tagName(cause), writer);
    }
    if (recovery.action) |action| {
        try writer.writeAll(",\"action\":");
        try writeJsonStr(@tagName(action), writer);
    }
    if (recovery.required_action != .none) {
        try writer.writeAll(",\"requiredAction\":");
        try writeJsonStr(@tagName(recovery.required_action), writer);
    }
    const reported_attempt = recovery.reportedAttempt();
    if (reported_attempt != 0) {
        try writer.print(",\"attempt\":{d}", .{reported_attempt});
    }
    if (recovery.attempt_limit != 0) {
        try writer.print(",\"attemptLimit\":{d}", .{recovery.attempt_limit});
    }
    if (recovery.delay_seconds != 0) {
        try writer.print(",\"delaySeconds\":{d}", .{recovery.delay_seconds});
    }
    try writer.print(",\"durable\":{s},\"message\":", .{if (durable) "true" else "false"});
    var label_buf: [1024]u8 = undefined;
    try writeJsonStr(i18n.acp.recoveryLabel(locale, recovery, &label_buf), writer);
    try writer.writeAll("}}}}");
}

pub const StopReason = enum {
    end_turn,
    max_output_tokens,
    max_model_turns,
    refused,
    cancelled,

    pub fn jsonString(self: StopReason) []const u8 {
        return switch (self) {
            .end_turn => "end_turn",
            .max_output_tokens => "max_output_tokens",
            .max_model_turns => "max_model_turns",
            .refused => "refused",
            .cancelled => "cancelled",
        };
    }
};

pub const ToolCallKind = enum {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    other,

    pub fn jsonString(self: ToolCallKind) []const u8 {
        return switch (self) {
            .read => "read",
            .edit => "edit",
            .delete => "delete",
            .move => "move",
            .search => "search",
            .execute => "execute",
            .think => "think",
            .fetch => "fetch",
            .other => "other",
        };
    }
};

pub const ToolCallStatus = enum {
    pending,
    in_progress,
    completed,
    failed,

    pub fn jsonString(self: ToolCallStatus) []const u8 {
        return switch (self) {
            .pending => "pending",
            .in_progress => "in_progress",
            .completed => "completed",
            .failed => "failed",
        };
    }
};

pub fn writeSessionUpdate(w: *std.Io.Writer, session_id: []const u8, update_json: []const u8) !void {
    try w.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, w);
    try w.writeAll(",\"update\":");
    try w.writeAll(update_json);
    try w.writeAll("}");
}

pub fn writeAgentMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

pub fn writeAgentThoughtChunk(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

pub fn writeUserMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

pub fn writeUserImageChunk(
    w: *std.Io.Writer,
    message_id: []const u8,
    media_type: []const u8,
    bytes: []const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"image\",\"data\":\"");
    try std.base64.standard.Encoder.encodeWriter(w, bytes);
    try w.writeAll("\",\"mimeType\":");
    try writeJsonStr(media_type, w);
    try w.writeAll("}}");
}

pub fn writeToolCall(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    name: []const u8,
    title: []const u8,
    kind: ToolCallKind,
    status: ToolCallStatus,
    raw_input: ?std.json.Value,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"name\":");
    try writeJsonStr(name, w);
    try w.writeAll(",\"title\":");
    try writeJsonStr(title, w);
    try w.writeAll(",\"kind\":");
    try writeJsonStr(kind.jsonString(), w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(status.jsonString(), w);
    if (raw_input) |value| {
        try w.writeAll(",\"rawInput\":");
        try std.json.Stringify.value(value, .{}, w);
    }
    try w.writeAll("}");
}

pub fn writeToolCallUpdate(w: *std.Io.Writer, tool_call_id: []const u8, status: ToolCallStatus, content_text: ?[]const u8) !void {
    try writeToolCallUpdateWithCommandResult(w, tool_call_id, status, content_text, null);
}

pub fn writeToolCallUpdateWithCommandResult(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    status: ToolCallStatus,
    content_text: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(status.jsonString(), w);
    if (content_text) |text| {
        try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
        try writeJsonStr(text, w);
        try w.writeAll("}}]");
    }
    if (command_result_json) |json| {
        try w.writeAll(",\"command_result\":");
        try w.writeAll(json);
    }
    try w.writeAll("}");
}

pub fn writeInitializeResponseWithOrchestration(
    w: *std.Io.Writer,
    image_prompts: bool,
    negotiated: bool,
) !void {
    try w.writeAll("{\"protocolVersion\":");
    try w.print("{d}", .{protocol_version});
    try w.writeAll(",\"agentCapabilities\":{");
    try w.writeAll("\"loadSession\":true,");
    try w.print("\"promptCapabilities\":{{\"image\":{s},\"audio\":false,\"embeddedContext\":true}},", .{if (image_prompts) "true" else "false"});
    try w.writeAll("\"mcpCapabilities\":{\"http\":true,\"sse\":true},");
    try w.writeAll("\"sessionCapabilities\":{\"list\":{},\"resume\":{},\"close\":{}}");
    try w.writeAll("},\"agentInfo\":{\"name\":\"reirin\",\"title\":\"reirin\",\"version\":");
    try writeJsonStr(build_options.version, w);
    try w.writeAll("},");
    try w.writeAll("\"authMethods\":[]");
    if (negotiated)
        try w.writeAll(",\"_meta\":{\"reirin\":{\"orchestration\":{\"version\":1}}}");
    try w.writeByte('}');
}

pub fn writePromptResponseWithOrchestration(
    w: *std.Io.Writer,
    reason: StopReason,
    usage: core_types.Usage,
    result: ?orchestration.Result,
) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(reason.jsonString(), w);
    try w.writeAll(",\"usage\":{");
    var first = true;
    inline for (.{
        .{ "inputTokens", usage.input_tokens },
        .{ "outputTokens", usage.output_tokens },
        .{ "cacheReadTokens", usage.cache_read_tokens },
        .{ "cacheWriteTokens", usage.cache_write_tokens },
        .{ "reasoningTokens", usage.reasoning_tokens },
    }) |field| {
        if (field[1]) |value| {
            if (!first) try w.writeByte(',');
            first = false;
            try writeJsonStr(field[0], w);
            try w.print(":{d}", .{value});
        }
    }
    try w.writeByte('}');
    if (result) |value| {
        try w.writeAll(",\"_meta\":{\"reirin\":{\"orchestration\":{\"result\":");
        try orchestration.writeResult(w, value);
        try w.writeAll("}}}");
    }
    try w.writeByte('}');
}

pub fn writeAvailableCommandsUpdate(w: *std.Io.Writer, commands_json: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"available_commands_update\",\"availableCommands\":");
    try w.writeAll(commands_json);
    try w.writeAll("}");
}

pub fn writeSessionInfoUpdate(w: *std.Io.Writer, title: []const u8, updated_at: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"session_info_update\",\"title\":");
    try writeJsonStr(title, w);
    try w.writeAll(",\"updatedAt\":");
    try writeJsonStr(updated_at, w);
    try w.writeAll("}");
}

pub fn writeEvidenceCardInfoUpdate(w: *std.Io.Writer, card: ?turn_evidence.Card) !void {
    try w.writeAll("{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"reirin\":{\"evidence_card\":");
    if (card) |evidence| {
        try turn_evidence.writeJson(evidence, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}}}");
}

pub fn writeUsageUpdate(w: *std.Io.Writer, used: u64, size: u64, complete_cost: ?f64) !void {
    try w.print("{{\"sessionUpdate\":\"usage_update\",\"used\":{d},\"size\":{d}", .{ used, size });
    if (complete_cost) |amount| {
        try w.print(",\"cost\":{{\"amount\":{d},\"currency\":\"USD\"}}", .{amount});
    }
    try w.writeAll("}");
}

test "initialize response writes orchestration metadata only when negotiated" {
    const alloc = std.testing.allocator;
    var escaped_version: std.Io.Writer.Allocating = .init(alloc);
    defer escaped_version.deinit();
    try writeJsonStr(build_options.version, &escaped_version.writer);

    for ([_]bool{ false, true }) |image_prompts| {
        const expected = try std.mem.concat(alloc, u8, &.{
            "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":{\"image\":",
            if (image_prompts) "true" else "false",
            ",\"audio\":false,\"embeddedContext\":true},\"mcpCapabilities\":{\"http\":true,\"sse\":true},\"sessionCapabilities\":{\"list\":{},\"resume\":{},\"close\":{}}},\"agentInfo\":{\"name\":\"reirin\",\"title\":\"reirin\",\"version\":",
            escaped_version.writer.buffered(),
            "},\"authMethods\":[]}",
        });
        defer alloc.free(expected);
        var unnegotiated: std.Io.Writer.Allocating = .init(alloc);
        defer unnegotiated.deinit();
        try writeInitializeResponseWithOrchestration(&unnegotiated.writer, image_prompts, false);
        try std.testing.expectEqualStrings(expected, unnegotiated.writer.buffered());

        const negotiated_expected = try std.mem.concat(alloc, u8, &.{
            expected[0 .. expected.len - 1],
            ",\"_meta\":{\"reirin\":{\"orchestration\":{\"version\":1}}}}",
        });
        defer alloc.free(negotiated_expected);
        var negotiated: std.Io.Writer.Allocating = .init(alloc);
        defer negotiated.deinit();
        try writeInitializeResponseWithOrchestration(&negotiated.writer, image_prompts, true);
        try std.testing.expectEqualStrings(negotiated_expected, negotiated.writer.buffered());
    }
}

test "prompt response writes usage at the root and nests the orchestration result" {
    const cases = [_]struct {
        reason: StopReason,
        usage: core_types.Usage,
        result: ?orchestration.Result,
        expected: []const u8,
    }{
        .{
            .reason = .end_turn,
            .usage = .{ .input_tokens = 10, .output_tokens = 4, .cache_read_tokens = 2, .cache_write_tokens = 1, .reasoning_tokens = 3 },
            .result = null,
            .expected = "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":10,\"outputTokens\":4,\"cacheReadTokens\":2,\"cacheWriteTokens\":1,\"reasoningTokens\":3}}",
        },
        .{
            .reason = .cancelled,
            .usage = .{},
            .result = null,
            .expected = "{\"stopReason\":\"cancelled\",\"usage\":{}}",
        },
        .{
            .reason = .end_turn,
            .usage = .{ .input_tokens = 12 },
            .result = .{
                .session_id = "s1",
                .outcome = .finished,
                .finish = .{ .status = .done, .summary = "Implemented" },
                .final_text = "Completed",
                .steps = 2,
                .tool_calls = 1,
                .changed_files = &.{"src/main.zig"},
            },
            .expected = "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":12},\"_meta\":{\"reirin\":{\"orchestration\":{\"result\":{\"sessionId\":\"s1\",\"outcome\":\"finished\",\"finish\":{\"status\":\"done\",\"summary\":\"Implemented\"},\"finalText\":\"Completed\",\"steps\":2,\"toolCalls\":1,\"changedFiles\":[\"src/main.zig\"]}}}}}",
        },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writePromptResponseWithOrchestration(&out.writer, case.reason, case.usage, case.result);
        try std.testing.expectEqualStrings(case.expected, out.writer.buffered());
    }
}
