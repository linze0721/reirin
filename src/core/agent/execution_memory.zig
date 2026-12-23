const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const model_provider = @import("../config/model_provider.zig");
const otel = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const message = @import("../shared/message.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

pub fn makePersistedToolResult(
    alloc: Allocator,
    tool_call_id_src: []const u8,
    tool_name_src: []const u8,
    status: types.PersistedToolStatus,
    output_src: []const u8,
    memory: ?types.ToolResultMemory,
) !types.PersistedToolResult {
    const tool_call_id = if (memory != null and memory.?.native != null) try mem_utils.dupe(alloc, tool_call_id_src) else try durableIdentifier(alloc, tool_call_id_src);
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try mem_utils.dupe(alloc, tool_name_src);
    errdefer mem_utils.free(alloc, tool_name);
    const output = try mem_utils.dupe(alloc, output_src);
    errdefer mem_utils.free(alloc, output);
    const output_handle = if (memory) |info| if (info.output_handle) |handle| try mem_utils.dupe(alloc, handle) else null else null;
    errdefer if (output_handle) |handle| mem_utils.free(alloc, handle);
    const preview = if (memory) |info| if (info.preview) |text| try mem_utils.dupe(alloc, text) else null else null;
    errdefer if (preview) |text| mem_utils.free(alloc, text);
    const command_output_replay = if (memory) |info| if (info.command_output_replay) |replay|
        try types.dupeCommandOutputReplay(alloc, replay)
    else
        null else null;
    errdefer if (command_output_replay) |replay| types.freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (memory) |info| if (info.tool_image_handle) |handle| try mem_utils.dupe(alloc, handle) else null else null;
    errdefer if (tool_image_handle) |handle| mem_utils.free(alloc, handle);
    const tool_images = if (memory) |info| if (tool_image_handle == null) try types.dupeToolImages(alloc, info.tool_images) else try alloc.alloc(types.ToolImage, 0) else try alloc.alloc(types.ToolImage, 0);
    errdefer types.freeToolImages(alloc, tool_images);
    const native = if (memory) |info| if (info.native) |value| try types.dupeNativeToolResult(alloc, value) else null else null;
    errdefer if (native) |value| types.freeNativeToolResult(alloc, value);
    var result: types.PersistedToolResult = .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = if (memory) |info| info.output_bytes else output_src.len,
        .stored_output_bytes = if (memory) |info| info.stored_output_bytes else output.len,
        .truncated = if (memory) |info| info.truncated else false,
        .provider_native = false,
        .native = native,
        .review_feedback = if (memory) |info| info.review_feedback else false,
        .created_at_ms = io_mod.milliTimestamp(),
        .command_output_replay = command_output_replay,
        .command_process_presentation = if (memory) |info| info.command_process_presentation else null,
        .terminal_action_presentation = if (memory) |info| info.terminal_action_presentation else null,
    };
    if (memory) |info| {
        if (info.committed_file_presentation) |presentation| {
            result.committed_file_presentation = try dupeCommittedFilePresentation(
                alloc,
                presentation,
            );
        }
    }
    return result;
}

pub fn buildNormalChatExecutionMemory(
    alloc: Allocator,
    messages: []const types.ChatMessage,
) !types.ExecutionMemory {
    return buildNormalExecutionMemory(ChatMessageAdapter, alloc, messages);
}

test "completed tool exchange retains provider replay with its assistant" {
    const alloc = std.testing.allocator;
    const state = types.ProviderReplay{
        .source = .{ .provider = model_provider.ProviderId.named("local"), .model = "test/model" },
        .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque\"}}}]",
    };
    const calls = [_]ToolCall{.{ .id = "read", .name = "read_file", .arguments_json = "{ \"path\": \"file\" }" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls, .provider_replay = state },
        .{ .role = .tool, .tool_call_id = "read", .tool_name = "read_file", .content = "contents", .tool_result_status = .success },
    };
    const execution = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    const stored = execution.tool_steps[0].provider_replay orelse return error.TestExpectedProviderReplay;
    try std.testing.expectEqualStrings(state.parts_json, stored.parts_json);
    try std.testing.expectEqualStrings(state.source.model, stored.source.model);
    try std.testing.expect(stored.parts_json.ptr != state.parts_json.ptr);
}

test "native execution memory owns provider bytes and exact paired identities" {
    const alloc = std.testing.allocator;
    const id = "native/sk-" ++ "a" ** 40 ++ ":1";
    for (std.meta.tags(types.NativeComputerKind)) |kind| {
        const raw_json = try alloc.dupe(u8, " { \"type\": \"computer_call\" }\n");
        const checks = try alloc.dupe(u8, " [ { \"id\": \"check_1\" } ] ");
        const calls = [_]ToolCall{.{ .id = id, .name = "computer", .arguments_json = "{}", .native = .{ .kind = kind, .raw_json = raw_json } }};
        const messages = [_]types.ChatMessage{
            .{ .role = .assistant, .tool_calls = &calls },
            .{ .role = .tool, .tool_call_id = id, .tool_name = "computer", .content = "OK", .tool_result_status = .success, .tool_result_memory = .{ .native = .{ .kind = kind, .acknowledged_safety_checks_json = checks } } },
        };
        const execution = try buildNormalChatExecutionMemory(alloc, &messages);
        alloc.free(raw_json);
        alloc.free(checks);
        var owns_execution = true;
        defer if (owns_execution) types.freeExecutionMemory(alloc, execution);
        const copy = try types.dupeExecutionMemory(alloc, execution);
        defer types.freeExecutionMemory(alloc, copy);
        types.freeExecutionMemory(alloc, execution);
        owns_execution = false;
        const call = copy.tool_steps[0].tool_calls[0];
        const result = copy.tool_steps[0].tool_results[0];
        try std.testing.expectEqualStrings(id, call.id);
        try std.testing.expectEqualStrings(id, result.tool_call_id);
        try std.testing.expectEqual(kind, call.native.?.kind);
        try std.testing.expectEqual(kind, result.native.?.kind);
        try std.testing.expectEqualStrings(" { \"type\": \"computer_call\" }\n", call.native.?.raw_json);
        try std.testing.expectEqualStrings(" [ { \"id\": \"check_1\" } ] ", result.native.?.acknowledged_safety_checks_json.?);
        try std.testing.expectEqual(types.ToolExecutionProvenance.reirin_local, call.provenance);
        try std.testing.expect(!result.provider_native);
    }
}

test "native execution memory frees partial metadata copies on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: Allocator) !void {
            const calls = [_]ToolCall{.{ .id = "native/call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = .openai_computer, .raw_json = "{\"call_id\":\"native/call:1\"}" } }};
            const execution = try buildNormalChatExecutionMemory(alloc, &.{
                .{ .role = .assistant, .tool_calls = &calls },
                .{ .role = .tool, .tool_call_id = calls[0].id, .tool_name = "computer", .content = "OK", .tool_result_status = .success, .tool_result_memory = .{ .native = .{ .kind = .openai_computer, .acknowledged_safety_checks_json = "[]" } } },
            });
            defer types.freeExecutionMemory(alloc, execution);
            const copy = try types.dupeExecutionMemory(alloc, execution);
            types.freeExecutionMemory(alloc, copy);
        }
    }.check, .{});
}

pub fn buildNormalMessageExecutionMemory(
    alloc: Allocator,
    messages: []const message.Message,
) !types.ExecutionMemory {
    return buildNormalExecutionMemory(MessageAdapter, alloc, messages);
}

pub fn dupeCompletedPersistedToolCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    results: []const types.PersistedToolResult,
) ![]ToolCall {
    if (calls.len == 0 or results.len == 0) return &.{};

    var copy: std.ArrayList(ToolCall) = .empty;
    errdefer {
        for (copy.items) |call| types.freeToolCall(alloc, call);
        copy.deinit(alloc);
    }
    for (calls) |call| {
        const completed = blk: {
            const durable_id = if (call.native != null) try mem_utils.dupe(alloc, call.id) else try durableIdentifier(alloc, call.id);
            defer mem_utils.free(alloc, durable_id);
            break :blk hasPersistedResultForCall(results, durable_id);
        };
        if (!completed) continue;

        const duplicated = try dupePersistedToolCall(alloc, call);
        copy.append(alloc, duplicated) catch |err| {
            types.freeToolCall(alloc, duplicated);
            return err;
        };
    }
    return copy.toOwnedSlice(alloc);
}

/// Display-only projection: masks secret-shaped spans and returns an owned
/// copy. Persisted history must use verbatim copies instead.
pub fn maskTextForDisplay(alloc: Allocator, text: []const u8) ![]u8 {
    const masked = text_utils.maskSecrets(alloc, text) catch
        return error.OutOfMemory;
    if (masked.ptr == text.ptr) return mem_utils.dupe(alloc, text);
    return @constCast(masked);
}

fn dupeCommittedFilePresentation(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
) !types.CommittedFilePresentation {
    const path = try mem_utils.dupe(alloc, presentation.path);
    errdefer mem_utils.free(alloc, path);
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, presentation.lines.len);
    errdefer mem_utils.free(alloc, lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| mem_utils.free(alloc, @constCast(line.text));
    }
    for (presentation.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try mem_utils.dupe(alloc, line.text),
        };
        copied_lines += 1;
    }
    const previous_content = if (presentation.previous_content) |content|
        try mem_utils.dupe(alloc, content)
    else
        null;
    errdefer if (previous_content) |content| mem_utils.free(alloc, content);
    const after_content = if (presentation.after_content) |content|
        try mem_utils.dupe(alloc, content)
    else
        null;
    errdefer if (after_content) |content| mem_utils.free(alloc, content);
    const lifecycle_id: ?types.ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .call_id = try durableIdentifier(alloc, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try mem_utils.dupe(alloc, handle)
    else
        null;
    errdefer if (content_handle) |handle| mem_utils.free(alloc, handle);
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
    };
}

pub fn appendFileEvidenceForTool(
    alloc: Allocator,
    files: *std.ArrayList(types.FileEvidence),
    call: ToolCall,
    status: types.PersistedToolStatus,
    memory: ?types.ToolResultMemory,
) !void {
    const action = fileEvidenceActionForTool(call.name);
    if (action == .unknown) return;
    if (action == .read) {
        if (memory) |info| {
            if (info.partial_read_paths) |paths| {
                for (paths) |path| {
                    const evidence = try makeFileEvidence(alloc, call, path, .read, status, null);
                    errdefer freeTransientFileEvidence(alloc, evidence);
                    try files.append(alloc, evidence);
                }
                return;
            }
        }
    }

    var parse_fallback = std.heap.stackFallback(4096, std.heap.c_allocator);
    var parsed = std.json.parseFromSlice(std.json.Value, parse_fallback.get(), call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const object = parsed.value.object;

    const path = switch (action) {
        .search => non_empty_string_field(object, "path") orelse
            non_empty_string_field(object, "directory") orelse
            non_empty_string_field(object, "query") orelse
            ".",
        else => non_empty_string_field(object, "path") orelse return,
    };

    const evidence = try makeFileEvidence(
        alloc,
        call,
        path,
        action,
        status,
        memory,
    );
    var owns_evidence = true;
    errdefer if (owns_evidence) freeTransientFileEvidence(alloc, evidence);
    try files.append(alloc, evidence);
    owns_evidence = false;
}

pub fn markStaleFileEvidence(files: []types.FileEvidence) void {
    for (files, 0..) |file, i| {
        if (file.status != .success or !isMutationFileAction(file.action)) continue;
        var prior_index: usize = 0;
        while (prior_index < i) : (prior_index += 1) {
            if (files[prior_index].action != .read) continue;
            if (std.mem.eql(u8, files[prior_index].path, file.path)) {
                files[prior_index].stale = true;
            }
        }
    }
}

pub fn findToolCallById(calls: []const ToolCall, id: []const u8) ?ToolCall {
    for (calls) |call| {
        if (std.mem.eql(u8, call.id, id)) return call;
    }
    return null;
}

const ChatMessageAdapter = struct {
    fn standalone(value: Message) bool {
        return value.standalone_response or value.provider_replay != null;
    }
    pub const Message = types.ChatMessage;

    fn providerReplay(value: Message) ?types.ProviderReplay {
        return value.provider_replay;
    }

    fn createdAtMs(value: Message) ?i64 {
        return value.created_at_ms;
    }

    fn toolStepCreatedAtMs(value: Message) ?i64 {
        return value.tool_step_created_at_ms;
    }

    fn isAssistant(value: Message) bool {
        return value.role == .assistant;
    }

    fn isTool(value: Message) bool {
        return value.role == .tool;
    }

    fn isUser(value: Message) bool {
        return value.role == .user;
    }

    fn isPermissionFeedback(value: Message) bool {
        return value.role == .user and value.permission_feedback;
    }

    fn toolCalls(value: Message) []const ToolCall {
        return value.tool_calls;
    }

    fn toolCallId(value: Message) ?[]const u8 {
        return value.tool_call_id;
    }

    fn toolName(value: Message) ?[]const u8 {
        return value.tool_name;
    }

    fn toolResultStatus(value: Message) ?types.PersistedToolStatus {
        return value.tool_result_status;
    }

    fn toolResultMemory(value: Message) ?types.ToolResultMemory {
        return value.tool_result_memory;
    }

    fn content(value: Message) ?[]const u8 {
        return value.content;
    }
};

const MessageAdapter = struct {
    fn standalone(_: Message) bool {
        return false;
    }
    pub const Message = message.Message;

    fn providerReplay(_: Message) ?types.ProviderReplay {
        return null;
    }

    fn createdAtMs(_: Message) ?i64 {
        return null;
    }

    fn toolStepCreatedAtMs(_: Message) ?i64 {
        return null;
    }

    fn isAssistant(value: Message) bool {
        return value.role == .assistant;
    }

    fn isTool(value: Message) bool {
        return value.role == .tool;
    }

    fn isUser(value: Message) bool {
        return value.role == .user;
    }

    fn isPermissionFeedback(value: Message) bool {
        return value.role == .user and value.permission_feedback;
    }

    fn toolCalls(value: Message) []const ToolCall {
        return value.tool_calls;
    }

    fn toolCallId(value: Message) ?[]const u8 {
        return value.tool_call_id;
    }

    fn toolName(value: Message) ?[]const u8 {
        return value.tool_name;
    }

    fn toolResultStatus(value: Message) ?types.PersistedToolStatus {
        return value.tool_result_status;
    }

    fn toolResultMemory(value: Message) ?types.ToolResultMemory {
        return value.tool_result_memory;
    }

    fn content(value: Message) ?[]const u8 {
        return if (value.content) |content_value| content_value.asText() else null;
    }
};

fn buildNormalExecutionMemory(
    comptime Adapter: type,
    alloc: Allocator,
    messages: []const Adapter.Message,
) !types.ExecutionMemory {
    var tool_steps: std.ArrayList(types.ToolExecutionStep) = .empty;
    errdefer {
        for (tool_steps.items) |step| {
            freeTransientToolExecutionStep(alloc, step);
        }
        tool_steps.deinit(alloc);
    }
    var files: std.ArrayList(types.FileEvidence) = .empty;
    errdefer {
        for (files.items) |file| {
            freeTransientFileEvidence(alloc, file);
        }
        files.deinit(alloc);
    }

    var i: usize = 0;
    while (i < messages.len) {
        const msg = messages[i];
        const tool_calls = Adapter.toolCalls(msg);
        if (!Adapter.isAssistant(msg)) {
            i += 1;
            continue;
        }
        if (tool_calls.len == 0) {
            if (Adapter.standalone(msg)) {
                const assistant = if (Adapter.content(msg)) |content| try mem_utils.dupe(alloc, content) else null;
                errdefer if (assistant) |text| mem_utils.free(alloc, text);
                const replay = try dupeUnchangedProviderReplay(alloc, Adapter.providerReplay(msg), Adapter.content(msg), assistant, &.{}, &.{});
                errdefer if (replay) |value| types.freeProviderReplay(alloc, value);
                try tool_steps.append(alloc, .{ .assistant = assistant, .created_at_ms = Adapter.createdAtMs(msg), .assistant_created_at_ms = Adapter.createdAtMs(msg), .provider_replay = replay });
            }
            i += 1;
            continue;
        }

        var results: std.ArrayList(types.PersistedToolResult) = .empty;
        errdefer {
            for (results.items) |result| {
                freeTransientPersistedToolResult(alloc, result);
            }
            results.deinit(alloc);
        }
        var result_source_call_ids: std.ArrayList([]const u8) = .empty;
        defer result_source_call_ids.deinit(alloc);

        var j = i + 1;
        var last_result_index: ?usize = null;
        while (j < messages.len and Adapter.isTool(messages[j])) : (j += 1) {
            const result_msg = messages[j];
            const tool_call_id = Adapter.toolCallId(result_msg) orelse continue;
            const call = findToolCallById(tool_calls, tool_call_id) orelse continue;
            const output = Adapter.content(result_msg) orelse "";
            const status = Adapter.toolResultStatus(result_msg) orelse
                return error.MissingToolResultStatus;
            var result_memory = Adapter.toolResultMemory(result_msg);
            if (call.native) |native| {
                if (result_memory == null) result_memory = .{};
                if (result_memory.?.native == null) result_memory.?.native = .{ .kind = native.kind };
            }
            const record = try makePersistedToolResult(
                alloc,
                tool_call_id,
                Adapter.toolName(result_msg) orelse call.name,
                status,
                output,
                result_memory,
            );
            var owns_record = true;
            errdefer if (owns_record) {
                freeTransientPersistedToolResult(alloc, record);
            };
            try results.append(alloc, record);
            owns_record = false;
            try result_source_call_ids.append(alloc, tool_call_id);
            last_result_index = results.items.len - 1;
            try appendFileEvidenceForTool(
                alloc,
                &files,
                call,
                status,
                result_memory,
            );
        }

        while (j < messages.len and Adapter.isUser(messages[j])) : (j += 1) {
            const feedback_msg = messages[j];
            if (!Adapter.isPermissionFeedback(feedback_msg)) continue;
            const text = Adapter.content(feedback_msg) orelse
                return error.MissingPermissionFeedbackContent;
            const index = if (Adapter.toolCallId(feedback_msg)) |tool_call_id|
                findResultIndexBySourceCallId(result_source_call_ids.items, tool_call_id) orelse continue
            else
                last_result_index orelse return error.PermissionFeedbackWithoutResult;
            try appendPersistedPermissionFeedback(alloc, &results.items[index], text);
        }

        if (results.items.len == 0) {
            results.deinit(alloc);
            i = j;
            continue;
        }

        const assistant = if (Adapter.content(msg)) |content|
            try mem_utils.dupe(alloc, content)
        else
            null;
        errdefer if (assistant) |text| mem_utils.free(alloc, text);
        const persisted_calls = try dupeCompletedPersistedToolCalls(
            alloc,
            tool_calls,
            results.items,
        );
        errdefer types.freeToolCallSlice(alloc, persisted_calls);
        const replay = try dupeUnchangedProviderReplay(alloc, Adapter.providerReplay(msg), Adapter.content(msg), assistant, tool_calls, persisted_calls);
        errdefer if (replay) |value| types.freeProviderReplay(alloc, value);
        const owned_results = try results.toOwnedSlice(alloc);
        errdefer types.freePersistedToolResults(alloc, owned_results);
        const step = types.ToolExecutionStep{
            .assistant = assistant,
            .created_at_ms = Adapter.toolStepCreatedAtMs(msg),
            .assistant_created_at_ms = Adapter.createdAtMs(msg),
            .provider_replay = replay,
            .tool_calls = persisted_calls,
            .tool_results = owned_results,
        };
        try tool_steps.append(alloc, step);
        i = j;
    }

    const owned_files = try files.toOwnedSlice(alloc);
    errdefer types.freeFileEvidenceSlice(alloc, owned_files);
    markStaleFileEvidence(owned_files);
    return .{
        .tool_steps = try tool_steps.toOwnedSlice(alloc),
        .files = owned_files,
    };
}

fn hasPersistedResultForCall(
    results: []const types.PersistedToolResult,
    call_id: []const u8,
) bool {
    for (results) |result| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return true;
    }
    return false;
}

fn findResultIndexBySourceCallId(
    source_call_ids: []const []const u8,
    call_id: []const u8,
) ?usize {
    for (source_call_ids, 0..) |source_call_id, index| {
        if (std.mem.eql(u8, source_call_id, call_id)) return index;
    }
    return null;
}

fn freeTransientToolExecutionStep(
    alloc: Allocator,
    step: types.ToolExecutionStep,
) void {
    if (step.assistant) |assistant| mem_utils.free(alloc, assistant);
    if (step.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
    types.freeToolCallSlice(alloc, step.tool_calls);
    types.freePersistedToolResults(alloc, step.tool_results);
}

/// Caller owns the copy. Never bind signed metadata to incomplete history.
pub fn dupeUnchangedProviderReplay(
    alloc: Allocator,
    replay: ?types.ProviderReplay,
    source_text: ?[]const u8,
    stored_text: ?[]const u8,
    source_calls: []const ToolCall,
    stored_calls: []const ToolCall,
) !?types.ProviderReplay {
    const value = replay orelse return null;
    var unchanged = std.mem.eql(u8, source_text orelse "", stored_text orelse "") and source_calls.len == stored_calls.len;
    if (unchanged) for (source_calls, stored_calls) |source, stored| {
        if (!std.mem.eql(u8, source.id, stored.id) or !std.mem.eql(u8, source.name, stored.name) or
            !try @import("../shared/json_comparison.zig").serializedEqual(alloc, source.arguments_json, stored.arguments_json))
        {
            unchanged = false;
            break;
        }
    };
    if (!unchanged) {
        otel.log(.warn, "session", .{}, "provider replay omitted reason=incomplete_association", .{});
        return null;
    }
    return try types.dupeProviderReplay(alloc, value);
}

pub fn freeTransientPersistedToolResult(
    alloc: Allocator,
    result: types.PersistedToolResult,
) void {
    mem_utils.free(alloc, result.tool_call_id);
    mem_utils.free(alloc, result.tool_name);
    mem_utils.free(alloc, result.output);
    types.freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| mem_utils.free(alloc, handle);
    if (result.output_handle) |handle| mem_utils.free(alloc, handle);
    if (result.preview) |preview| mem_utils.free(alloc, preview);
    types.freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    }
    if (result.native) |value| types.freeNativeToolResult(alloc, value);
}

fn appendPersistedPermissionFeedback(
    alloc: Allocator,
    result: *types.PersistedToolResult,
    text: []const u8,
) !void {
    const owned = try mem_utils.dupe(alloc, text);
    errdefer mem_utils.free(alloc, owned);

    const prior = result.permission_feedback;
    const appended = try alloc.alloc([]u8, prior.len + 1);
    errdefer mem_utils.free(alloc, appended);
    @memcpy(appended[0..prior.len], prior);
    appended[prior.len] = owned;
    if (prior.len > 0) mem_utils.free(alloc, prior);
    result.permission_feedback = appended;
}

fn freeTransientFileEvidence(
    alloc: Allocator,
    file: types.FileEvidence,
) void {
    mem_utils.free(alloc, file.path);
    if (file.new_path) |new_path| mem_utils.free(alloc, new_path);
    mem_utils.free(alloc, file.tool_call_id);
    mem_utils.free(alloc, file.tool_name);
}

pub fn dupePersistedToolCall(alloc: Allocator, call: ToolCall) !ToolCall {
    const id = if (call.native != null) try mem_utils.dupe(alloc, call.id) else try durableIdentifier(alloc, call.id);
    errdefer mem_utils.free(alloc, id);
    const name = try mem_utils.dupe(alloc, call.name);
    errdefer mem_utils.free(alloc, name);
    const arguments_json = try mem_utils.dupe(alloc, call.arguments_json);
    errdefer mem_utils.free(alloc, arguments_json);
    const provisional_id = if (call.provisional_id) |value| if (call.native != null) try mem_utils.dupe(alloc, value) else try durableIdentifier(alloc, value) else null;
    errdefer if (provisional_id) |value| mem_utils.free(alloc, value);
    const provider_result = if (call.provider_result) |result| try mem_utils.dupe(alloc, result) else null;
    errdefer if (provider_result) |result| mem_utils.free(alloc, result);
    const native: ?types.NativeToolCall = if (call.native) |value| .{ .kind = value.kind, .raw_json = try mem_utils.dupe(alloc, value.raw_json) } else null;
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .native = native,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
        .code_origin = call.code_origin,
    };
}

const ArgumentRedactionPolicy = struct {
    web_fetch: bool = false,
};

/// Client-facing display projection of tool-call arguments (ACP replay).
/// Persisted history keeps arguments verbatim; only display surfaces mask.
pub fn redactToolArgumentsJson(
    alloc: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return maskTextForDisplay(alloc, arguments_json),
    };
    defer parsed.deinit();

    const policy = ArgumentRedactionPolicy{
        .web_fetch = std.mem.eql(u8, tool_name, "web_fetch"),
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writeRedactedJsonValue(alloc, &out.writer, parsed.value, policy, false);
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeRedactedJsonValue(
    alloc: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    policy: ArgumentRedactionPolicy,
    redact_value: bool,
) !void {
    if (redact_value) {
        try std.json.Stringify.value("[REDACTED]", .{}, writer);
        return;
    }

    switch (value) {
        .object => |object| {
            try writer.writeByte('{');
            var iter = object.iterator();
            var first = true;
            while (iter.next()) |entry| {
                if (!first) try writer.writeByte(',');
                first = false;
                try std.json.Stringify.value(entry.key_ptr.*, .{}, writer);
                try writer.writeByte(':');
                if (policy.web_fetch and
                    std.mem.eql(u8, entry.key_ptr.*, "url") and
                    entry.value_ptr.* == .string)
                {
                    const display_url = try text_utils.redactUrlForDisplay(
                        alloc,
                        entry.value_ptr.string,
                    );
                    defer mem_utils.free(alloc, display_url);
                    try writeMaskedJsonString(alloc, writer, display_url);
                } else {
                    try writeRedactedJsonValue(
                        alloc,
                        writer,
                        entry.value_ptr.*,
                        policy,
                        isCredentialArgumentKey(entry.key_ptr.*),
                    );
                }
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte(',');
                try writeRedactedJsonValue(alloc, writer, item, policy, false);
            }
            try writer.writeByte(']');
        },
        .string => |text| try writeMaskedJsonString(alloc, writer, text),
        else => try std.json.Stringify.value(value, .{}, writer),
    }
}

fn writeMaskedJsonString(
    alloc: Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
) !void {
    const masked = text_utils.maskSecrets(alloc, text) catch return error.OutOfMemory;
    defer if (masked.ptr != text.ptr) mem_utils.free(alloc, @constCast(masked));
    try std.json.Stringify.value(masked, .{}, writer);
}

fn isCredentialArgumentKey(key: []const u8) bool {
    const exact = [_][]const u8{
        "password",
        "passwd",
        "token",
        "api_key",
        "apikey",
        "secret",
        "secret_key",
        "secretkey",
        "client_secret",
        "clientsecret",
        "access_token",
        "accesstoken",
        "refresh_token",
        "refreshtoken",
        "auth_token",
        "authtoken",
        "id_token",
        "idtoken",
        "private_key",
        "privatekey",
        "access_key",
        "accesskey",
        "authorization",
        "cookie",
        "set_cookie",
        "setcookie",
        "credential",
        "credentials",
    };
    for (exact) |candidate| {
        if (std.ascii.eqlIgnoreCase(key, candidate)) return true;
    }
    return false;
}

fn makeFileEvidence(
    alloc: Allocator,
    call: ToolCall,
    path_src: []const u8,
    action: types.FileEvidenceAction,
    status: types.PersistedToolStatus,
    memory: ?types.ToolResultMemory,
) !types.FileEvidence {
    const path = try mem_utils.dupe(alloc, path_src);
    errdefer mem_utils.free(alloc, path);
    const tool_call_id = try durableIdentifier(alloc, call.id);
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try mem_utils.dupe(alloc, call.name);
    errdefer mem_utils.free(alloc, tool_name);
    const model_view_covers_full_file = if (memory) |info|
        (info.model_view_covers_full_file orelse false) and
            !info.truncated
    else
        false;
    return .{
        .path = path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = action,
        .status = status,
        .model_view_covers_full_file = status == .success and
            action == .read and
            model_view_covers_full_file,
        .stale = false,
    };
}

pub fn fileEvidenceActionForTool(tool_name: []const u8) types.FileEvidenceAction {
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "write_file")) return .write;
    if (std.mem.eql(u8, tool_name, "edit_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .search;
    return .unknown;
}

fn non_empty_string_field(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

fn isMutationFileAction(action: types.FileEvidenceAction) bool {
    return switch (action) {
        .write, .edit => true,
        else => false,
    };
}

fn durableIdentifier(alloc: Allocator, value: []const u8) ![]u8 {
    const masked = try text_utils.maskSecrets(alloc, value);
    if (masked.ptr == value.ptr) return mem_utils.dupe(alloc, value);
    defer mem_utils.free(alloc, @constCast(masked));

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..12].*, .lower);
    return std.fmt.allocPrint(alloc, "redacted-{s}", .{&hex});
}

test "execution memory persists secret-bearing arguments results and provider output verbatim" {
    const runtime_execution_memory = @import("runtime/execution_memory.zig");
    const ChatMessage = types.ChatMessage;
    const alloc = std.testing.allocator;
    const arguments_json = "{\"command\":\"echo ok && AI_GATEWAY_KEY=abcdefghijklmnop\",\"api_key\":\"secret-value-123456\"}";
    const provider_result = "provider echoed sk-abcdefghijklmnopqrstuvwxyz123456";
    const result_output = "TOOL_DATA_TOKEN=abcdefghijklmnopqrstuvwxyz\nBearer abcdefghijklmnopqrstuvwxyz1234";
    var calls = [_]ToolCall{.{
        .id = "call_secret",
        .name = "run_command",
        .arguments_json = arguments_json,
        .provider_result = provider_result,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = result_output, .tool_call_id = "call_secret", .tool_name = "run_command", .tool_result_status = .success },
    };

    const memory = try runtime_execution_memory.buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const persisted_call = memory.tool_steps[0].tool_calls[0];
    const persisted_result = memory.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(result_output, persisted_result.output);
    try std.testing.expectEqualStrings(provider_result, persisted_call.provider_result.?);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, persisted_call.arguments_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("secret-value-123456", parsed.value.object.get("api_key").?.string);
}

test "execution memory removes token-shaped call ids from JSON" {
    const runtime_execution_memory = @import("runtime/execution_memory.zig");
    const session_codec = @import("../session/session_codec.zig");
    const ChatMessage = types.ChatMessage;
    const alloc = std.testing.allocator;
    const secret_id = "sk-abcdefghijklmnop";
    var calls = [_]ToolCall{.{
        .id = secret_id,
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
        .provisional_id = secret_id,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "README",
            .tool_call_id = secret_id,
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .model_view_covers_full_file = true,
            },
        },
    };

    const memory = try runtime_execution_memory.buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqualStrings(
        memory.tool_steps[0].tool_calls[0].id,
        memory.tool_steps[0].tool_results[0].tool_call_id,
    );
    try std.testing.expectEqualStrings(
        memory.tool_steps[0].tool_calls[0].id,
        memory.files[0].tool_call_id,
    );

    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try session_codec.writeExecutionMemoryJson(
        &json.writer,
        memory,
        .presentation,
    );
    try std.testing.expect(std.mem.find(u8, json.written(), secret_id) == null);
}

test "display masking preserves benign secret-like words" {
    const alloc = std.testing.allocator;
    const input =
        "The tokenizer counts ordinary tokens.\n" ++
        "The secretariat published a public report.\n" ++
        "A token is a lexical unit.\n" ++
        "Authorization is an HTTP header.\n" ++
        "A cookie policy can be public.";
    const masked = try maskTextForDisplay(alloc, input);
    defer alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "redactToolArgumentsJson redacts credential keys without hiding benign metadata" {
    const alloc = std.testing.allocator;
    const arguments_json =
        \\{"token_count":128,"authorization_docs":"public","cookie_policy":"strict","token":"secret-value-123456","client_secret":"hidden-value-123456"}
    ;
    const redacted = try redactToolArgumentsJson(alloc, "mcp__fixture__echo", arguments_json);
    defer alloc.free(redacted);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        redacted,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqual(
        @as(i64, 128),
        parsed.value.object.get("token_count").?.integer,
    );
    try std.testing.expectEqualStrings(
        "public",
        parsed.value.object.get("authorization_docs").?.string,
    );
    try std.testing.expectEqualStrings(
        "strict",
        parsed.value.object.get("cookie_policy").?.string,
    );
    try std.testing.expectEqualStrings(
        "[REDACTED]",
        parsed.value.object.get("token").?.string,
    );
    try std.testing.expectEqualStrings(
        "[REDACTED]",
        parsed.value.object.get("client_secret").?.string,
    );
}

test "durable execution memory pseudonymizes sensitive call ids consistently" {
    const alloc = std.testing.allocator;
    const secret_id = "sk-abcdefghijklmnop";
    const call = ToolCall{
        .id = secret_id,
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
        .provisional_id = secret_id,
    };
    const result = try makePersistedToolResult(
        alloc,
        call.id,
        call.name,
        .success,
        "notes",
        .{ .model_view_covers_full_file = true },
    );
    defer freeTransientPersistedToolResult(alloc, result);

    const persisted_calls = try dupeCompletedPersistedToolCalls(
        alloc,
        &.{call},
        &.{result},
    );
    defer types.freeToolCallSlice(alloc, persisted_calls);

    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        .{ .model_view_covers_full_file = true },
    );

    try std.testing.expectEqual(@as(usize, 1), persisted_calls.len);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expect(!std.mem.eql(u8, secret_id, result.tool_call_id));
    try std.testing.expectEqualStrings(result.tool_call_id, persisted_calls[0].id);
    try std.testing.expectEqualStrings(result.tool_call_id, persisted_calls[0].provisional_id.?);
    try std.testing.expectEqualStrings(result.tool_call_id, files.items[0].tool_call_id);
}

test "durable execution memory preserves committed file presentation verbatim and reuses the call identity" {
    const alloc = std.testing.allocator;
    const secret_id = "ghp_abcdefghijklmnopqrstuvwxyz12345678901234";
    const secret_text = "API_KEY=abcdefghijklmnopqrstuvwxyz";
    const preview_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = secret_text },
        .{ .kind = .elision, .text = "more secret rows omitted" },
    };
    const calls = [_]ToolCall{.{
        .id = secret_id,
        .name = "write_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"secret\"}",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "wrote notes.txt",
            .tool_call_id = secret_id,
            .tool_name = "write_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .committed_file_presentation = .{
                    .path = "secrets/notes.txt",
                    .kind = .added,
                    .lines = &preview_lines,
                    .additions = 120,
                    .deletions = 0,
                    .truncated = true,
                    .after_content = secret_text ++ "\n",
                    .lifecycle_id = .{ .turn_id = 8, .call_id = secret_id },
                },
            },
        },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    const result = memory.tool_steps[0].tool_results[0];
    const presentation = result.committed_file_presentation orelse return error.TestExpectedPresentation;

    try std.testing.expectEqualStrings("secrets/notes.txt", presentation.path);
    try std.testing.expectEqualStrings(secret_text, presentation.lines[0].text);
    try std.testing.expectEqualStrings(secret_text ++ "\n", presentation.after_content.?);
    try std.testing.expectEqualStrings(result.tool_call_id, presentation.lifecycle_id.?.call_id);
    try std.testing.expectEqualStrings(memory.tool_steps[0].tool_calls[0].id, presentation.lifecycle_id.?.call_id);

    try std.testing.expectEqual(@as(usize, 1), memory.files.len);
    try std.testing.expectEqualStrings("notes.txt", memory.files[0].path);
    try std.testing.expectEqual(types.FileEvidenceAction.write, memory.files[0].action);
    try std.testing.expectEqualStrings(result.tool_call_id, memory.files[0].tool_call_id);
}

test "search file evidence normalizes missing and empty roots" {
    const alloc = std.testing.allocator;
    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }

    const calls = [_]ToolCall{
        .{
            .id = "call_empty_root",
            .name = "grep_files",
            .arguments_json = "{\"pattern\":\"needle\",\"path\":\"\"}",
        },
        .{
            .id = "call_default_root",
            .name = "glob_files",
            .arguments_json = "{\"pattern\":\"*.zig\"}",
        },
    };
    for (calls) |call| {
        try appendFileEvidenceForTool(alloc, &files, call, .success, null);
    }

    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings(".", files.items[0].path);
    try std.testing.expectEqualStrings(".", files.items[1].path);
}

test "normal execution memory attaches marked permission feedback to its tool result by source call" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_feedback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"original\"}",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "wrote note.txt",
            .tool_call_id = "call_feedback",
            .tool_name = "write_file",
            .tool_result_status = .success,
        },
        .{
            .role = .user,
            .content = "read it after writing",
            .permission_feedback = true,
        },
        .{
            .role = .user,
            .content = "then summarize the exact contents",
            .permission_feedback = true,
        },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);

    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const result = memory.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 2), result.permission_feedback.len);
    try std.testing.expectEqualStrings("read it after writing", result.permission_feedback[0]);
    try std.testing.expectEqualStrings(
        "then summarize the exact contents",
        result.permission_feedback[1],
    );

    var scanned_calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{\"command\":\"printf first\"}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{\"command\":\"printf second\"}" },
    };
    const scanned_messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = scanned_calls[0..] },
        .{ .role = .tool, .content = "first command completed", .tool_call_id = scanned_calls[0].id, .tool_name = scanned_calls[0].name, .tool_result_status = .success },
        .{ .role = .tool, .content = "second command completed", .tool_call_id = scanned_calls[1].id, .tool_name = scanned_calls[1].name, .tool_result_status = .success },
        .{ .role = .user, .content = "first command feedback marker", .tool_call_id = scanned_calls[0].id, .permission_feedback = true },
        .{ .role = .user, .content = "custom hint", .permission_feedback = false },
        .{ .role = .user, .content = "second command feedback marker", .tool_call_id = scanned_calls[1].id, .permission_feedback = true },
    };
    const scanned = try buildNormalChatExecutionMemory(alloc, &scanned_messages);
    defer types.freeExecutionMemory(alloc, scanned);
    const results = scanned.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results[0].permission_feedback.len);
    try std.testing.expectEqualStrings("first command feedback marker", results[0].permission_feedback[0]);
    try std.testing.expectEqual(@as(usize, 1), results[1].permission_feedback.len);
    try std.testing.expectEqualStrings("second command feedback marker", results[1].permission_feedback[0]);
}

test "normal execution-memory builders reject missing tool result status identically" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_missing_status",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing.txt\"}",
    }};
    const chat_messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "ignored unmatched",
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = "missing status",
            .tool_call_id = calls[0].id,
            .tool_name = calls[0].name,
        },
    };
    const message_messages = [_]message.Message{
        message.Message.assistantBorrowed(null, calls[0..]),
        .{
            .role = .tool,
            .content = .{ .text = "ignored unmatched" },
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = .{ .text = "missing status" },
            .tool_call_id = calls[0].id,
            .tool_name = calls[0].name,
        },
    };

    try std.testing.expectError(
        error.MissingToolResultStatus,
        buildNormalChatExecutionMemory(alloc, &chat_messages),
    );
    try std.testing.expectError(
        error.MissingToolResultStatus,
        buildNormalMessageExecutionMemory(alloc, &message_messages),
    );
}

test "read_file query spans retain partial evidence across builders and mutations" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "query-spans", .name = "read_file", .arguments_json = "{\"query\":\"find handlers\",\"path\":\"src\"}" },
        .{ .id = "write-first", .name = "write_file", .arguments_json = "{\"path\":\"src/first.zig\",\"content\":\"updated\"}" },
        .{ .id = "edit-omitted", .name = "edit_file", .arguments_json = "{\"path\":\"src/omitted.zig\"}" },
    };
    const query_memory: types.ToolResultMemory = .{
        .partial_read_paths = &.{ "src/first.zig", "src/second.zig", "src/first.zig" },
        .model_view_covers_full_file = true,
    };
    const chat_messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "query spans", .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success, .tool_result_memory = query_memory },
        .{ .role = .tool, .content = "updated", .tool_call_id = calls[1].id, .tool_name = calls[1].name, .tool_result_status = .success },
        .{ .role = .tool, .content = "updated", .tool_call_id = calls[2].id, .tool_name = calls[2].name, .tool_result_status = .success },
    };
    const message_messages = [_]message.Message{
        message.Message.assistantBorrowed(null, calls[0..]),
        .{ .role = .tool, .content = .{ .text = "query spans" }, .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success, .tool_result_memory = query_memory },
        .{ .role = .tool, .content = .{ .text = "updated" }, .tool_call_id = calls[1].id, .tool_name = calls[1].name, .tool_result_status = .success },
        .{ .role = .tool, .content = .{ .text = "updated" }, .tool_call_id = calls[2].id, .tool_name = calls[2].name, .tool_result_status = .success },
    };
    const chat_memory = try buildNormalChatExecutionMemory(alloc, &chat_messages);
    defer types.freeExecutionMemory(alloc, chat_memory);
    const message_memory = try buildNormalMessageExecutionMemory(alloc, &message_messages);
    defer types.freeExecutionMemory(alloc, message_memory);
    for ([_]types.ExecutionMemory{ chat_memory, message_memory }) |memory| {
        try std.testing.expectEqual(@as(usize, 5), memory.files.len);
        for (query_memory.partial_read_paths.?, 0..) |path, index| {
            const evidence = memory.files[index];
            try std.testing.expectEqualStrings(path, evidence.path);
            try std.testing.expectEqualStrings(calls[0].id, evidence.tool_call_id);
            try std.testing.expectEqualStrings("read_file", evidence.tool_name);
            try std.testing.expectEqual(types.FileEvidenceAction.read, evidence.action);
            try std.testing.expectEqual(types.PersistedToolStatus.success, evidence.status);
            try std.testing.expect(!evidence.model_view_covers_full_file);
            try std.testing.expectEqual(index != 1, evidence.stale);
        }
        try std.testing.expectEqualStrings("src/first.zig", memory.files[3].path);
        try std.testing.expectEqual(types.FileEvidenceAction.write, memory.files[3].action);
        try std.testing.expectEqualStrings("src/omitted.zig", memory.files[4].path);
        try std.testing.expectEqual(types.FileEvidenceAction.edit, memory.files[4].action);
    }
}

test "read_file query spans with no returned spans record no root read" {
    const alloc = std.testing.allocator;
    const call = ToolCall{
        .id = "query-empty",
        .name = "read_file",
        .arguments_json = "{\"query\":\"find absent handler\",\"path\":\"src\"}",
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{
            .role = .tool,
            .content = "{\"spans\":[],\"omitted\":[]}",
            .tool_call_id = call.id,
            .tool_name = call.name,
            .tool_result_status = .success,
            .tool_result_memory = .{ .partial_read_paths = &.{} },
        },
    };
    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 0), memory.files.len);
}

test "normal execution-memory builders clean every allocation failure" {
    const ChatCheck = struct {
        fn run(alloc: Allocator) !void {
            var calls = [_]ToolCall{
                .{
                    .id = "call_read",
                    .name = "read_file",
                    .arguments_json = "{\"path\":\"notes.txt\"}",
                },
                .{
                    .id = "call_write",
                    .name = "write_file",
                    .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"updated\"}",
                },
            };
            const messages = [_]types.ChatMessage{
                .{
                    .role = .assistant,
                    .content = "assistant",
                    .tool_calls = calls[0..],
                },
                .{
                    .role = .tool,
                    .content = "read result",
                    .tool_call_id = calls[0].id,
                    .tool_name = calls[0].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .model_view_covers_full_file = true,
                        .partial_read_paths = &.{ "notes.txt", "other.txt" },
                    },
                },
                .{
                    .role = .tool,
                    .content = "write result",
                    .tool_call_id = calls[1].id,
                    .tool_name = calls[1].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .output_handle = "result-call_write-write_file.txt",
                        .preview = "write preview",
                        .output_bytes = 256,
                        .stored_output_bytes = 128,
                        .truncated = true,
                    },
                },
            };

            const memory = try buildNormalChatExecutionMemory(alloc, &messages);
            defer types.freeExecutionMemory(alloc, memory);
            try std.testing.expectEqual(@as(usize, 3), memory.files.len);
            try std.testing.expect(memory.files[0].stale);
        }
    };
    const MessageCheck = struct {
        fn run(alloc: Allocator) !void {
            var calls = [_]ToolCall{
                .{
                    .id = "call_read",
                    .name = "read_file",
                    .arguments_json = "{\"path\":\"notes.txt\"}",
                },
                .{
                    .id = "call_write",
                    .name = "write_file",
                    .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"updated\"}",
                },
            };
            const messages = [_]message.Message{
                message.Message.assistantBorrowed("assistant", calls[0..]),
                .{
                    .role = .tool,
                    .content = .{ .text = "read result" },
                    .tool_call_id = calls[0].id,
                    .tool_name = calls[0].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .model_view_covers_full_file = true,
                        .partial_read_paths = &.{ "notes.txt", "other.txt" },
                    },
                },
                .{
                    .role = .tool,
                    .content = .{ .text = "write result" },
                    .tool_call_id = calls[1].id,
                    .tool_name = calls[1].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .output_handle = "result-call_write-write_file.txt",
                        .preview = "write preview",
                        .output_bytes = 256,
                        .stored_output_bytes = 128,
                        .truncated = true,
                    },
                },
            };

            const memory = try buildNormalMessageExecutionMemory(alloc, &messages);
            defer types.freeExecutionMemory(alloc, memory);
            try std.testing.expectEqual(@as(usize, 3), memory.files.len);
            try std.testing.expect(memory.files[0].stale);
        }
    };

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        ChatCheck.run,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        MessageCheck.run,
        .{},
    );
}
