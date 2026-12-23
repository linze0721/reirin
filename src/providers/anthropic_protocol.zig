//! Anthropic Messages API codec: request serialization and the SSE reducer.
//! Transport, credentials, and headers belong to anthropic_adapter.zig.
const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse = @import("sse.zig");
const chat = @import("chat_completions_protocol.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const model_provider = @import("../core/config/model_provider.zig");
const native_history = @import("../core/computer/native_history.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const Error = chat.Error;
pub const ToolChoiceMode = configured_provider.ToolChoiceMode;

/// The Messages API requires max_tokens, so it is the only protocol that sends
/// an output cap: model metadata when declared, otherwise this fallback.
pub const fallback_max_tokens: u32 = 8192;
/// Anthropic's `output_config.effort` levels, lowest first.
const effort_levels = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };

pub const Options = struct {
    /// `.send` also sends the default `auto` choice; forced choices always go out.
    tool_choice_mode: ToolChoiceMode = .omit,
    /// Borrowed only during serialization; includes the configured authority binding.
    provider: ?*const model_provider.ProviderId = null,
    default_max_tokens: u32 = fallback_max_tokens,
};

/// Maps a reirin effort to Anthropic's `output_config.effort`. `auto` and
/// `none` send no effort (the model default, no thinking); `minimal` is the
/// lowest Anthropic level. Unknown names are unsupported.
fn effort_level(effort: types.ReasoningEffort) Error!?[]const u8 {
    const name = switch (effort) {
        .auto => return null,
        .named => effort.label(),
    };
    if (std.mem.eql(u8, name, "none")) return null;
    if (std.mem.eql(u8, name, "minimal")) return effort_levels[0];
    for (effort_levels) |level| if (std.mem.eql(u8, level, name)) return level;
    return error.UnsupportedProviderOption;
}

fn validate_request(request: stream_provider.RequestData) Error!void {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.fast) return error.UnsupportedProviderOption;
    if (options.reasoning) |effort| _ = try effort_level(effort);
    if (request.json_object and request.response_format != null) return error.UnsupportedProviderOption;
    if (request.response_format) |format| if (format.schema != .object) return error.InvalidStructuredResponseSchema;
    if (request.vision_mode != .unavailable) return error.UnsupportedVision;
    switch (request.tools.computer) {
        .none, .anthropic_toolset => {},
        .anthropic_20251124 => if (request.tools.computer_display_width == 0 or request.tools.computer_display_height == 0) return error.InvalidToolSelection,
        .openai_computer => return error.UnsupportedProviderOption,
    }
    // Verified snapshots come only from the look executor's single-turn
    // structured request; they attach to its one user message.
    if (request.verified_images) |images| if (images.len != 0 and (request.messages.len != 1 or
        request.messages[0].role != .user or request.messages[0].images.len != 0)) return error.InvalidVerifiedImagePlacement;
    for (request.messages) |message| {
        if (message.images.len != 0 and message.role != .user) return error.InvalidProviderPrompt;
        if (message.provider_replay != null and message.role != .assistant) return error.InvalidProviderState;
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolHistory;
        // Permission feedback names its source call but serializes as user text.
        if (message.role != .tool and message.tool_call_id != null and
            !(message.role == .user and message.permission_feedback)) return error.InvalidToolHistory;
        if (message.role != .assistant and message.content == null) return error.InvalidProviderPrompt;
        if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) return error.InvalidProviderPrompt;
    }
}

// Replay envelope: {"content":[thinking|redacted_thinking blocks],"_tool_call_ids":[...]}.
// The association list never reaches the wire. Signed blocks are indivisible:
// dropping an associated call drops the whole sequence.
const replay_content_field = "content";
const association_field = "_tool_call_ids";
const max_replay_tools = 256;

fn parse_replay(alloc: Allocator, raw: []const u8) Error!std.json.Parsed(std.json.Value) {
    if (raw.len > types.ProviderReplay.max_bytes) return error.ReplayTooLarge;
    try chat.check_json_depth(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProviderState;
    const fields = parsed.value.object;
    if (fields.count() != 2) return error.InvalidProviderState;
    const blocks = fields.get(replay_content_field) orelse return error.InvalidProviderState;
    if (blocks != .array or blocks.array.items.len == 0) return error.InvalidProviderState;
    for (blocks.array.items) |block| try validate_replay_block(block);
    const ids = fields.get(association_field) orelse return error.InvalidProviderState;
    if (ids != .array or ids.array.items.len > max_replay_tools) return error.InvalidProviderState;
    for (ids.array.items, 0..) |id, index| {
        if (id != .string or id.string.len == 0 or id.string.len > 256) return error.InvalidProviderState;
        for (ids.array.items[0..index]) |prior| if (std.mem.eql(u8, id.string, prior.string)) return error.InvalidProviderState;
    }
    return parsed;
}

fn validate_replay_block(block: std.json.Value) Error!void {
    if (block != .object) return error.InvalidProviderState;
    const fields = block.object;
    const kind = fields.get("type") orelse return error.InvalidProviderState;
    if (kind != .string) return error.InvalidProviderState;
    const expected: []const []const u8 = if (std.mem.eql(u8, kind.string, "thinking"))
        &.{ "type", "thinking", "signature" }
    else if (std.mem.eql(u8, kind.string, "redacted_thinking"))
        &.{ "type", "data" }
    else
        return error.InvalidProviderState;
    if (fields.count() != expected.len) return error.InvalidProviderState;
    for (expected[1..]) |key| {
        const value = fields.get(key) orelse return error.InvalidProviderState;
        if (value != .string) return error.InvalidProviderState;
    }
}

fn replay_calls_match(fields: std.json.ObjectMap, calls: []const types.ToolCall) bool {
    const ids = fields.get(association_field).?.array.items;
    if (ids.len != calls.len) return false;
    for (ids, calls) |id, call| if (!std.mem.eql(u8, id.string, call.id)) return false;
    return true;
}

/// Borrows the whole validated sequence or drops it; never edits signed blocks.
pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, _: bool, reasoning: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    if (!reasoning) return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    defer parsed.deinit();
    return if (replay_calls_match(parsed.value.object, calls)) value else null;
}

/// Caller owns the returned bytes. Replay whose source differs from
/// `options.provider` is stripped from a shallow projection.
pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    // Scratch must be independent of the request-body writer's allocator so
    // transient image snapshots, replay ASTs, and projections do not strand in
    // a caller's arena or defeat in-place growth of `out`.
    const scratch = std.heap.c_allocator;
    var history_arena: std.heap.ArenaAllocator = .init(scratch);
    defer history_arena.deinit();
    var request = input;
    request.messages = try native_history.project(history_arena.allocator(), input.messages, input.tools.computer);
    try validate_request(request);
    // Native history is projected only for the outgoing body. The stream
    // reducer still receives the original request and validates no replay.
    for (request.messages) |message| {
        for (message.tool_calls) |call| if (call.native) |native| {
            const compatible = switch (native.kind) {
                .anthropic_toolset => request.tools.computer == .anthropic_toolset,
                .anthropic_20251124 => request.tools.computer == .anthropic_20251124,
                .openai_computer => false,
            };
            if (!compatible) return error.UnsupportedToolProvenance;
        };
    }
    var projected: ?[]types.ChatMessage = null;
    if (options.provider) |provider| {
        projected = try types.projectProviderReplay(scratch, request.messages, .{ .provider = provider.*, .model = request.model });
    } else {
        for (request.messages) |message| if (message.provider_replay != null) return error.UnsupportedReplay;
    }
    defer if (projected) |messages| mem_utils.free(scratch, messages);
    request.messages = projected orelse request.messages;
    try chat.validate_history(scratch, request.messages);
    // Anthropic rejects tool_use history without tool definitions, so `none`
    // still advertises the tools and forbids them through tool_choice.
    var functions = try select_functions(scratch, request);
    defer functions.deinit(scratch);
    var projection = tool_call_ids.Projection.init(scratch, request.messages) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolCallId,
    };
    defer projection.deinit(scratch);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    write_request(&out.writer, scratch, request, options, functions.items, &projection) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt, error.UnsupportedToolProvenance => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

fn select_functions(alloc: Allocator, request: stream_provider.RequestData) Error!std.ArrayList(chat.Function) {
    const native = request.tools.computer != .none;
    var functions = try chat.select_functions(alloc, request.tools, if (native or request.tool_choice == .none) .auto else request.tool_choice);
    errdefer functions.deinit(alloc);
    // Both computer versions reserve this name, but toolset member names may
    // overlap ordinary custom tools: their namespace disambiguates the calls.
    if (native) for (functions.items) |function| {
        if (std.mem.eql(u8, function.name, "computer")) return error.InvalidToolSelection;
    };
    return functions;
}

/// Anthropic requires the final assistant tool turn to open with its signed
/// thinking when thinking is enabled; without that replay, thinking stays off.
fn tool_loop_has_thinking(messages: []const types.ChatMessage) bool {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        const message = messages[index];
        if (message.role != .assistant) continue;
        // Replay reaching here matched this route; write_message validates it.
        return message.tool_calls.len == 0 or message.provider_replay != null;
    }
    return true;
}

/// Adaptive thinking lets the model size its reasoning from the effort level.
/// It is omitted for a forced tool choice, which Anthropic rejects with
/// thinking, and for a tool loop whose assistant turn lacks signed thinking.
fn adaptive_thinking(request: stream_provider.RequestData, forced_tool: bool) bool {
    if (forced_tool) return false;
    return tool_loop_has_thinking(request.messages);
}

const Role = enum { user, assistant };

const cache_breakpoint = ",\"cache_control\":{\"type\":\"ephemeral\"}";

/// Merges consecutive same-role messages into one Anthropic turn.
const Turns = struct {
    writer: *std.Io.Writer,
    current: ?Role = null,
    blocks: usize = 0,
    /// Thinking blocks reject `cache_control`; every other block accepts it.
    last_block_cacheable: bool = false,

    fn open(self: *Turns, role: Role) !void {
        if (self.current == role) return;
        if (self.current != null) try self.writer.writeAll("]},");
        try self.writer.writeAll("{\"role\":");
        try std.json.Stringify.value(@tagName(role), .{}, self.writer);
        try self.writer.writeAll(",\"content\":[");
        self.current = role;
        self.blocks = 0;
    }

    fn block(self: *Turns) !void {
        if (self.blocks != 0) try self.writer.writeByte(',');
        self.blocks += 1;
        self.last_block_cacheable = true;
    }

    /// Marks the final block of the latest turn so the whole conversation
    /// prefix is cached for the next request. Every block is a JSON object
    /// still held by the request's allocating writer, so its closing brace is
    /// reopened in place.
    fn close(self: *Turns) !void {
        if (self.current == null) return;
        if (self.last_block_cacheable) {
            self.writer.undo(1);
            try self.writer.writeAll(cache_breakpoint ++ "}");
        }
        try self.writer.writeAll("]}");
    }
};

fn write_text_block(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll("{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, writer);
    try writer.writeByte('}');
}

fn write_image_block_encoded(writer: *std.Io.Writer, media_type: []const u8, base64_data: []const u8) !void {
    try writer.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
    try std.json.Stringify.value(media_type, .{}, writer);
    try writer.writeAll(",\"data\":\"");
    try writer.writeAll(base64_data);
    try writer.writeAll("\"}}");
}

fn write_image_block_raw(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8) !void {
    try writer.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
    try std.json.Stringify.value(media_type, .{}, writer);
    try writer.writeAll(",\"data\":\"");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.standard.Encoder.encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try writer.writeAll("\"}}");
}

fn non_empty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

fn parse_native_block(alloc: Allocator, call: types.ToolCall) Error!std.json.Parsed(std.json.Value) {
    const native = call.native orelse return error.InvalidProviderState;
    if (native.kind == .openai_computer) return error.UnsupportedToolProvenance;
    if (native.raw_json.len > types.ToolCall.max_arguments_bytes + 1024 * 1024) return error.InvalidProviderState;
    try chat.check_json_depth(native.raw_json);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, native.raw_json, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProviderState;
    const fields = parsed.value.object;
    for ([_]struct { []const u8, []const u8 }{ .{ "type", "tool_use" }, .{ "id", call.id }, .{ "name", call.name } }) |field| {
        const value = fields.get(field[0]) orelse return error.InvalidProviderState;
        if (value != .string or !std.mem.eql(u8, value.string, field[1])) return error.InvalidProviderState;
    }
    const input = fields.get("input") orelse return error.InvalidProviderState;
    if (input != .object) return error.InvalidProviderState;
    if (native.kind == .anthropic_toolset) {
        const namespace = fields.get("toolset_name") orelse return error.InvalidProviderState;
        if (namespace != .string) return error.InvalidProviderState;
        chat.validate_name(namespace.string) catch return error.InvalidProviderState;
        if (!std.mem.eql(u8, namespace.string, "computer")) return error.UnsupportedToolProvenance;
    } else if (!std.mem.eql(u8, call.name, "computer") or non_null(fields, "toolset_name") != null) return error.InvalidProviderState;
    return parsed;
}

fn write_result_namespace(writer: *std.Io.Writer, calls: []const types.ToolCall, id: []const u8) !void {
    for (calls) |call| {
        if (!std.mem.eql(u8, call.id, id)) continue;
        const native = call.native orelse return;
        if (native.kind != .anthropic_toolset) return;
        // The preceding assistant block validated the admitted namespace.
        try writer.writeAll(",\"toolset_name\":\"computer\"");
        return;
    }
}

/// `verified` holds in-memory snapshots appended after a user row's own images.
fn write_message(turns: *Turns, alloc: Allocator, message: types.ChatMessage, verified: []const image_attachments.VerifiedSnapshot, projection: *const tool_call_ids.Projection, calls: []const types.ToolCall) !void {
    const writer = turns.writer;
    switch (message.role) {
        .system => unreachable,
        .user => {
            // Anthropic rejects empty text blocks; an empty user row carries nothing.
            const historical_images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
            if (non_empty(message.content) == null and message.images.len == 0 and verified.len == 0 and historical_images.len == 0) return;
            try turns.open(.user);
            if (non_empty(message.content)) |text| {
                try turns.block();
                try write_text_block(writer, text);
            }
            for (message.images) |image| {
                var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch return error.ImageUnavailable;
                defer snapshot.deinit(alloc);
                try turns.block();
                try write_image_block_raw(writer, snapshot.media_type, snapshot.bytes);
            }
            for (verified) |snapshot| {
                try turns.block();
                try write_image_block_raw(writer, snapshot.media_type, snapshot.bytes);
            }
            for (historical_images) |image| {
                try turns.block();
                try write_image_block_encoded(writer, image.mime_type, image.data);
            }
        },
        .tool => {
            try turns.open(.user);
            try turns.block();
            try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
            try std.json.Stringify.value(projection.resolve(message.tool_call_id.?), .{}, writer);
            try write_result_namespace(writer, calls, message.tool_call_id.?);
            try writer.writeAll(",\"content\":");
            const images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
            if (images.len == 0 or try chat.toolResultDenied(message)) {
                try std.json.Stringify.value(message.content.?, .{}, writer);
            } else {
                try writer.writeByte('[');
                var wrote = false;
                if (non_empty(message.content)) |text| {
                    try write_text_block(writer, text);
                    wrote = true;
                }
                for (images) |image| {
                    if (wrote) try writer.writeByte(',');
                    try write_image_block_encoded(writer, image.mime_type, image.data);
                    wrote = true;
                }
                try writer.writeByte(']');
            }
            if (message.tool_result_status == .failure) try writer.writeAll(",\"is_error\":true");
            try writer.writeByte('}');
        },
        .assistant => {
            var replay: ?std.json.Parsed(std.json.Value) = if (message.provider_replay) |value| try parse_replay(alloc, value.parts_json) else null;
            defer if (replay) |*parsed| parsed.deinit();
            if (replay) |parsed| if (!replay_calls_match(parsed.value.object, message.tool_calls)) return error.InvalidProviderState;
            // Only stripped replay can leave an assistant row with nothing to say.
            if (replay == null and non_empty(message.content) == null and message.tool_calls.len == 0) return;
            try turns.open(.assistant);
            // Signed thinking must precede the text and tool_use it produced.
            if (replay) |parsed| for (parsed.value.object.get(replay_content_field).?.array.items) |block| {
                try turns.block();
                try std.json.Stringify.value(block, .{}, writer);
                turns.last_block_cacheable = false;
            };
            if (non_empty(message.content)) |text| {
                try turns.block();
                try write_text_block(writer, text);
            }
            for (message.tool_calls) |call| {
                var native = if (call.native != null) try parse_native_block(alloc, call) else null;
                defer if (native) |*parsed| parsed.deinit();
                try turns.block();
                try writer.writeAll("{\"type\":\"tool_use\",\"id\":");
                try std.json.Stringify.value(projection.resolve(call.id), .{}, writer);
                try writer.writeAll(",\"name\":");
                try std.json.Stringify.value(call.name, .{}, writer);
                if (native) |parsed| {
                    var fields = parsed.value.object.iterator();
                    while (fields.next()) |field| {
                        const key = field.key_ptr.*;
                        if (std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "input")) continue;
                        try writer.writeByte(',');
                        try std.json.Stringify.value(key, .{}, writer);
                        try writer.writeByte(':');
                        try std.json.Stringify.value(field.value_ptr.*, .{}, writer);
                    }
                }
                // validate_history proved these bytes are one JSON object.
                try writer.writeAll(",\"input\":");
                try writer.writeAll(std.mem.trim(u8, call.arguments_json, " \t\r\n"));
                try writer.writeByte('}');
            }
        },
    }
}

fn write_request(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, options: Options, functions: []const chat.Function, projection: *const tool_call_ids.Projection) !void {
    const max_tokens = options.default_max_tokens;
    if (max_tokens == 0) return error.InvalidOutputLimit;
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.print(",\"max_tokens\":{d},\"stream\":true", .{max_tokens});

    var last_system: ?usize = null;
    for (request.instructions, 0..) |instruction, index| {
        if (non_empty(instruction.content) != null) last_system = index;
    }
    // Anthropic has no JSON-schema output mode; a structured request appends
    // the schema as the final system block, which then carries the breakpoint.
    // JSON-object requests add neither a native field nor a system instruction.
    const format = request.response_format;
    if (last_system != null or format != null) {
        try writer.writeAll(",\"system\":[");
        var first = true;
        if (last_system) |last| for (request.instructions[0 .. last + 1], 0..) |instruction, index| {
            const text = non_empty(instruction.content) orelse continue;
            if (!first) try writer.writeByte(',');
            first = false;
            try writer.writeAll("{\"type\":\"text\",\"text\":");
            try std.json.Stringify.value(text, .{}, writer);
            // One breakpoint after the stable prefix caches all system text.
            if (index == last and format == null) try writer.writeAll(cache_breakpoint);
            try writer.writeByte('}');
        };
        if (format) |structured| {
            if (!first) try writer.writeByte(',');
            var text: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&text);
            try text.writer.writeAll("Respond with only a JSON object (no prose, no code fences) that validates against this JSON Schema named ");
            try text.writer.writeAll(structured.name);
            try text.writer.writeAll(": ");
            try std.json.Stringify.value(structured.schema, .{}, &text.writer);
            try writer.writeAll("{\"type\":\"text\",\"text\":");
            try std.json.Stringify.value(text.written(), .{}, writer);
            try writer.writeAll(cache_breakpoint ++ "}");
        }
        try writer.writeByte(']');
    }

    try writer.writeAll(",\"messages\":[");
    var turns: Turns = .{ .writer = writer };
    // validate_request pins verified snapshots to the sole user message.
    const verified = request.verified_images orelse &.{};
    var calls: []const types.ToolCall = &.{};
    for (request.messages) |message| {
        if (message.role == .assistant) calls = message.tool_calls;
        try write_message(&turns, alloc, message, if (message.role == .user) verified else &.{}, projection, calls);
    }
    try turns.close();
    try writer.writeByte(']');

    const native = request.tools.computer != .none;
    const forced = request.tool_choice == .required and (functions.len != 0 or native);
    if (functions.len != 0 or native) {
        try writer.writeAll(",\"tools\":[");
        if (native) {
            switch (request.tools.computer) {
                .anthropic_toolset => try writer.writeAll("{\"type\":\"computer_toolset_20260801\""),
                .anthropic_20251124 => try writer.print("{{\"type\":\"computer_20251124\",\"name\":\"computer\",\"display_width_px\":{d},\"display_height_px\":{d}", .{ request.tools.computer_display_width, request.tools.computer_display_height }),
                .none, .openai_computer => unreachable,
            }
            if (functions.len == 0) try writer.writeAll(cache_breakpoint);
            try writer.writeByte('}');
        }
        for (functions, 0..) |function, index| {
            if (index != 0 or native) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try std.json.Stringify.value(function.name, .{}, writer);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"input_schema\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try std.json.Stringify.value(schema, .{}, writer),
            }
            // Tools precede system in Anthropic's cache order; this breakpoint
            // keeps the tool block cached when the system prompt changes.
            if (index == functions.len - 1) try writer.writeAll(cache_breakpoint);
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
        const serial = if (request.provider_options.parallel_tool_calls) |parallel| !parallel else false;
        switch (request.tool_choice) {
            .none => try writer.writeAll(",\"tool_choice\":{\"type\":\"none\"}"),
            .auto => if (options.tool_choice_mode == .send or serial) {
                try writer.writeAll(",\"tool_choice\":{\"type\":\"auto\"");
                if (serial) try writer.writeAll(",\"disable_parallel_tool_use\":true");
                try writer.writeByte('}');
            },
            .required => {
                // A single candidate is pinned by name; otherwise any tool.
                if (functions.len == 1 and !native) {
                    try writer.writeAll(",\"tool_choice\":{\"type\":\"tool\",\"name\":");
                    try std.json.Stringify.value(functions[0].name, .{}, writer);
                } else try writer.writeAll(",\"tool_choice\":{\"type\":\"any\"");
                if (serial) try writer.writeAll(",\"disable_parallel_tool_use\":true");
                try writer.writeByte('}');
            },
        }
    }
    if (request.provider_options.reasoning) |effort| if (try effort_level(effort)) |level| {
        if (adaptive_thinking(request, forced)) try writer.writeAll(",\"thinking\":{\"type\":\"adaptive\"}");
        try writer.writeAll(",\"output_config\":{\"effort\":");
        try std.json.Stringify.value(level, .{}, writer);
        try writer.writeByte('}');
    };
    try writer.writeByte('}');
}

pub const Limits = struct {
    event_bytes: usize = 1024 * 1024,
    total_wire_bytes: usize = 32 * 1024 * 1024,
    events: usize = 100_000,
    tool_calls: usize = 128,
    identity_bytes: usize = 256,
    arguments_bytes: usize = types.ToolCall.max_arguments_bytes,
    content_bytes: usize = 8 * 1024 * 1024,
    reasoning_bytes: usize = types.ProviderReplay.max_bytes,
};

pub const Deltas = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_input: ?[]const u8 = null,
    tool_started: ?struct { id: []const u8, name: []const u8, arguments_json: []const u8 } = null,
};

const Block = struct {
    kind: enum { text, thinking, redacted_thinking, tool_use },
    open: bool = true,
    /// Thinking text or redacted data.
    text: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
    tool: usize = 0,

    fn deinit(self: *Block, alloc: Allocator) void {
        self.text.deinit(alloc);
        self.signature.deinit(alloc);
    }
};

const Tool = struct {
    id: ?[]u8,
    name: ?[]u8,
    arguments: std.ArrayList(u8) = .empty,
    native: ?types.NativeToolCall = null,
    classified: chat.ClassifiedArguments = .{},
    /// content_block_stop arrived, so the arguments are final.
    complete: bool = false,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| mem_utils.free(alloc, id);
        if (self.name) |name| mem_utils.free(alloc, name);
        if (self.native) |native| mem_utils.free(alloc, native.raw_json);
        self.arguments.deinit(alloc);
    }

    fn finish_native(self: *Tool, alloc: Allocator, scratch: Allocator) (Error || std.Io.Writer.Error)!void {
        const native = if (self.native) |*value| value else return;
        var parsed = std.json.parseFromSlice(std.json.Value, scratch, native.raw_json, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidProviderState,
        };
        defer parsed.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try out.writer.writeByte('{');
        var fields = parsed.value.object.iterator();
        while (fields.next()) |field| {
            if (std.mem.eql(u8, field.key_ptr.*, "input")) continue;
            try std.json.Stringify.value(field.key_ptr.*, .{}, &out.writer);
            try out.writer.writeByte(':');
            try std.json.Stringify.value(field.value_ptr.*, .{}, &out.writer);
            try out.writer.writeByte(',');
        }
        try out.writer.writeAll("\"input\":");
        try out.writer.writeAll(self.arguments.items);
        try out.writer.writeByte('}');
        const raw = try out.toOwnedSlice();
        mem_utils.free(alloc, native.raw_json);
        native.raw_json = raw;
    }
};

/// Single-owner, request-local state machine over Anthropic SSE events. No
/// I/O or callbacks. Any accept/finish failure poisons the reducer; deinit
/// remains mandatory. A successful finish transfers independent owned results.
pub const Reducer = struct {
    alloc: Allocator,
    event_arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    limits: Limits,
    telemetry_evidence: ?*stream_provider.AttemptEvidence = null,
    choice: types.ToolChoice,
    legacy_computer: bool = false,
    blocks: std.ArrayList(Block) = .empty,
    tools: std.ArrayList(Tool) = .empty,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    reasoning_bytes: usize = 0,
    stop_reason: ?types.ProviderFinishReason = null,
    refused: bool = false,
    /// Borrowed credential masked out of in-stream error details.
    credential: ?[]const u8 = null,
    failure_detail: ?[]u8 = null,
    failure_cause: ?types.ProviderFailureCause = null,
    phase: enum { initial, receiving, stopped, done, closed } = .initial,
    event_count: usize = 0,
    json_bytes: usize = 0,

    pub fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        try validate_request(request);
        // Selection validates the advertised set; unadvertised calls are the
        // runtime's to reject, so the reducer keeps no names.
        var functions = try select_functions(alloc, request);
        functions.deinit(alloc);
        return .{ .alloc = alloc, .limits = limits, .choice = request.tool_choice, .legacy_computer = request.tools.computer == .anthropic_20251124, .telemetry_evidence = request.telemetry_evidence };
    }

    pub fn deinit(self: *Reducer) void {
        self.event_arena.deinit();
        for (self.blocks.items) |*block| block.deinit(self.alloc);
        self.blocks.deinit(self.alloc);
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        self.content.deinit(self.alloc);
        if (self.generation_id) |id| mem_utils.free(self.alloc, id);
        if (self.failure_detail) |detail| mem_utils.free(self.alloc, detail);
        self.* = undefined;
    }

    const EventType = enum { ping, @"error", message_start, message_delta, message_stop, content_block_start, content_block_delta, content_block_stop };

    fn record_rejection(self: *Reducer, data: []const u8, kind: []const u8) void {
        const evidence = self.telemetry_evidence orelse return;
        if (evidence.rejected_event != null) return;
        evidence.rejected_event = .{ .kind = kind, .ordinal = self.event_count, .bytes = data.len };
        if (!telemetry.contentEnabled()) return;
        const rejected = &evidence.rejected_event.?;
        const raw = if (self.credential) |credential| blk: {
            // Decode alternate JSON escapes before matching the credential.
            // The redactor withholds data it cannot safely normalize.
            if (std.mem.findScalar(u8, data, '\\') != null) break :blk chat.redact_error_detail(self.alloc, data, credential) catch return;
            const owned = mem_utils.dupe(self.alloc, data) catch return;
            chat.mask_wire_credential(self.alloc, owned, credential) catch {
                mem_utils.free(self.alloc, owned);
                return;
            };
            break :blk owned;
        } else data;
        defer if (raw.ptr != data.ptr) mem_utils.free(self.alloc, raw);
        const masked = text_utils.maskSecrets(self.alloc, raw) catch return;
        defer if (masked.ptr != raw.ptr) mem_utils.free(self.alloc, masked);
        var safe = text_utils.encodeTerminalSafe(self.alloc, masked, rejected.excerpt.len) catch return;
        defer safe.deinit(self.alloc);
        @memcpy(rejected.excerpt[0..safe.bytes.len], safe.bytes);
        rejected.excerpt_len = safe.bytes.len;
    }

    /// Accepts one framed data event. Returned slices borrow reducer storage
    /// until the next mutation or deinit.
    pub fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        switch (self.phase) {
            .closed, .done => return error.StreamClosed,
            else => {},
        }
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        var category: []const u8 = "invalid_json";
        errdefer |err| switch (@as(anyerror, err)) {
            error.InvalidChunk, error.InvalidFinishReason, error.JsonTooDeep => self.record_rejection(data, category),
            else => {},
        };
        try chat.check_json_depth(data);
        defer _ = self.event_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        const event_alloc = self.event_arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, event_alloc, data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        category = "invalid_envelope";
        const root = try object(parsed.value);
        if (root.contains("error")) category = "invalid_error_envelope";
        const raw_kind = try string(root.get("type") orelse return error.InvalidChunk);
        if (raw_kind.len == 0) return error.InvalidChunk;
        // Anthropic can add new event types. Only recognized events are
        // subject to message ordering and block index rules.
        const kind = std.meta.stringToEnum(EventType, raw_kind) orelse return .{};
        category = @tagName(kind);
        if (kind == .ping) return .{};
        if (kind == .@"error") {
            try self.accept_error(root);
            return .{};
        }
        if (kind == .message_start) {
            if (self.phase != .initial) return error.InvalidChunk;
            const message = try object(root.get("message") orelse return error.InvalidChunk);
            if (non_null(message, "model")) |model| if (model == .string) {
                if (self.telemetry_evidence) |evidence| evidence.observeResponseModel(model.string);
            };
            if (non_null(message, "role")) |role| if (!std.mem.eql(u8, try string(role), "assistant")) return error.InvalidChunk;
            if (non_null(message, "id")) |id| {
                const text = try string(id);
                if (text.len == 0) return error.InvalidChunk;
                if (text.len > self.limits.identity_bytes) return error.IdentityTooLarge;
                self.generation_id = try mem_utils.dupe(self.alloc, text);
            }
            if (non_null(message, "usage")) |usage| try self.accept_usage(usage);
            self.phase = .receiving;
            return .{};
        }
        if (kind == .message_stop) {
            // message_stop without a stop_reason ends an interrupted response.
            self.phase = .done;
            return .{};
        }
        if (kind == .message_delta) {
            if (self.phase != .receiving) return error.InvalidChunk;
            // A stop_reason while a block is still open cannot settle that
            // block; the response is interrupted at this point.
            for (self.blocks.items) |block| if (block.open) {
                self.phase = .done;
                return .{};
            };
            const delta = try object(root.get("delta") orelse return error.InvalidChunk);
            const reason = try string(non_null(delta, "stop_reason") orelse return error.InvalidFinishReason);
            self.stop_reason = if (std.mem.eql(u8, reason, "end_turn") or std.mem.eql(u8, reason, "stop_sequence"))
                .stop
            else if (std.mem.eql(u8, reason, "tool_use"))
                .tool_calls
            else if (std.mem.eql(u8, reason, "max_tokens"))
                .length
            else if (std.mem.eql(u8, reason, "refusal")) blk: {
                self.refused = true;
                break :blk .content_filter;
            } else return error.InvalidFinishReason;
            if (non_null(root, "usage")) |usage| try self.accept_usage(usage);
            self.phase = .stopped;
            return .{};
        }
        if (self.phase != .receiving) return error.InvalidChunk;
        const index = try index_value(root.get("index") orelse return error.InvalidChunk);
        if (kind == .content_block_start) return self.start_block(index, try object(root.get("content_block") orelse return error.InvalidChunk));
        if (index >= self.blocks.items.len or !self.blocks.items[index].open) return error.InvalidChunk;
        if (kind == .content_block_delta) return self.accept_delta(index, try object(root.get("delta") orelse return error.InvalidChunk));
        return self.stop_block(index);
    }

    /// An in-stream error event is terminal: the response becomes a
    /// provider_error completion carrying a bounded, credential-masked detail.
    fn accept_error(self: *Reducer, root: std.json.ObjectMap) Error!void {
        const failure = try object(root.get("error") orelse return error.InvalidChunk);
        const kind = try string(failure.get("type") orelse return error.InvalidChunk);
        const message = if (non_null(failure, "message")) |value| try string(value) else "Provider stream reported an error";
        self.failure_detail = try chat.stream_failure_detail(self.alloc, kind, message, self.credential);
        self.failure_cause = chat.stream_failure_cause(kind);
        self.phase = .done;
    }

    fn start_block(self: *Reducer, index: usize, block: std.json.ObjectMap) Error!Deltas {
        if (index != self.blocks.items.len) return error.InvalidChunk;
        const kind = try string(block.get("type") orelse return error.InvalidChunk);
        if (std.mem.eql(u8, kind, "text")) {
            try self.blocks.append(self.alloc, .{ .kind = .text });
            const text = try string(block.get("text") orelse return error.InvalidChunk);
            return .{ .content = try self.append_content(text) };
        }
        if (std.mem.eql(u8, kind, "thinking")) {
            try self.blocks.append(self.alloc, .{ .kind = .thinking });
            const entry = &self.blocks.items[index];
            const text = try string(block.get("thinking") orelse return error.InvalidChunk);
            if (non_null(block, "signature")) |signature| _ = try self.append_reasoning(&entry.signature, try string(signature));
            return .{ .reasoning = try self.append_reasoning(&entry.text, text) };
        }
        if (std.mem.eql(u8, kind, "redacted_thinking")) {
            try self.blocks.append(self.alloc, .{ .kind = .redacted_thinking });
            _ = try self.append_reasoning(&self.blocks.items[index].text, try string(block.get("data") orelse return error.InvalidChunk));
            return .{};
        }
        if (std.mem.eql(u8, kind, "tool_use")) {
            if (self.choice == .none) return error.UnexpectedToolCall;
            if (self.tools.items.len == self.limits.tool_calls) return error.TooManyTools;
            const id = try string(block.get("id") orelse return error.InvalidToolCallId);
            if (id.len == 0) return error.InvalidToolCallId;
            if (id.len > self.limits.identity_bytes) return error.IdentityTooLarge;
            for (self.tools.items) |tool| if (std.mem.eql(u8, tool.id.?, id)) return error.ConflictingIdentity;
            const name = try string(block.get("name") orelse return error.InvalidToolName);
            // Unadvertised names reach the runtime, which pairs an unsupported-tool
            // failure; only names that could never replay break the stream.
            try chat.validate_name(name);
            var tool: Tool = .{ .id = try mem_utils.dupe(self.alloc, id), .name = null };
            errdefer tool.deinit(self.alloc);
            tool.name = try mem_utils.dupe(self.alloc, name);
            const namespace = if (non_null(block, "toolset_name")) |value| try string(value) else null;
            if (namespace) |value| {
                if (value.len > self.limits.identity_bytes) return error.IdentityTooLarge;
                try chat.validate_name(value);
            }
            if (namespace != null or (self.legacy_computer and std.mem.eql(u8, name, "computer"))) {
                const raw_json = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .object = block }, .{});
                tool.native = .{
                    .kind = if (namespace != null) .anthropic_toolset else .anthropic_20251124,
                    .raw_json = raw_json,
                };
            }
            // Streams normally open with `{}` and deliver input as JSON deltas.
            // Any other start input is kept verbatim for stop_block to classify.
            if (non_null(block, "input")) |input| {
                if (input != .object or input.object.count() != 0) {
                    const encoded = try std.json.Stringify.valueAlloc(self.event_arena.allocator(), input, .{});
                    try chat.append_bounded(self.alloc, &tool.arguments, encoded, self.limits.arguments_bytes, error.ArgumentsTooLarge);
                }
            }
            try self.blocks.ensureUnusedCapacity(self.alloc, 1);
            try self.tools.append(self.alloc, tool);
            self.blocks.appendAssumeCapacity(.{ .kind = .tool_use, .tool = self.tools.items.len - 1 });
            return .{};
        }
        return error.InvalidChunk;
    }

    fn accept_delta(self: *Reducer, index: usize, delta: std.json.ObjectMap) Error!Deltas {
        const block = &self.blocks.items[index];
        const kind = try string(delta.get("type") orelse return error.InvalidChunk);
        if (std.mem.eql(u8, kind, "text_delta")) {
            if (block.kind != .text) return error.InvalidChunk;
            return .{ .content = try self.append_content(try string(delta.get("text") orelse return error.InvalidChunk)) };
        }
        if (std.mem.eql(u8, kind, "thinking_delta")) {
            if (block.kind != .thinking) return error.InvalidChunk;
            return .{ .reasoning = try self.append_reasoning(&block.text, try string(delta.get("thinking") orelse return error.InvalidChunk)) };
        }
        if (std.mem.eql(u8, kind, "signature_delta")) {
            if (block.kind != .thinking) return error.InvalidChunk;
            _ = try self.append_reasoning(&block.signature, try string(delta.get("signature") orelse return error.InvalidChunk));
            return .{};
        }
        if (std.mem.eql(u8, kind, "input_json_delta")) {
            if (block.kind != .tool_use) return error.InvalidChunk;
            const arguments = &self.tools.items[block.tool].arguments;
            const start = arguments.items.len;
            try chat.append_bounded(self.alloc, arguments, try string(delta.get("partial_json") orelse return error.InvalidChunk), self.limits.arguments_bytes, error.ArgumentsTooLarge);
            return .{ .tool_input = if (arguments.items.len > start) arguments.items[start..] else null };
        }
        return error.InvalidChunk;
    }

    fn stop_block(self: *Reducer, index: usize) Error!Deltas {
        const block = &self.blocks.items[index];
        block.open = false;
        switch (block.kind) {
            .text, .redacted_thinking => return .{},
            // A signature is what makes thinking replayable; unsigned thinking is malformed.
            .thinking => return if (block.signature.items.len == 0) error.InvalidChunk else .{},
            .tool_use => {
                const tool = &self.tools.items[block.tool];
                if (tool.arguments.items.len == 0) try tool.arguments.appendSlice(self.alloc, "{}");
                tool.classified = try chat.classify_arguments(self.alloc, &tool.arguments);
                tool.finish_native(self.alloc, self.event_arena.allocator()) catch |err| switch (err) {
                    error.WriteFailed => return error.OutOfMemory,
                    else => |failure| return failure,
                };
                tool.complete = true;
                return .{ .tool_started = .{ .id = tool.id.?, .name = tool.name.?, .arguments_json = tool.arguments.items } };
            },
        }
    }

    fn append_content(self: *Reducer, text: []const u8) Error!?[]const u8 {
        const start = self.content.items.len;
        try chat.append_bounded(self.alloc, &self.content, text, self.limits.content_bytes, error.ContentTooLarge);
        return if (self.content.items.len > start) self.content.items[start..] else null;
    }

    fn append_reasoning(self: *Reducer, destination: *std.ArrayList(u8), text: []const u8) Error!?[]const u8 {
        const limit = @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes);
        if (text.len > limit - self.reasoning_bytes) return error.ReplayTooLarge;
        self.reasoning_bytes += text.len;
        const start = destination.items.len;
        try destination.appendSlice(self.alloc, text);
        return if (destination.items.len > start) destination.items[start..] else null;
    }

    /// Anthropic reports cumulative counters; later snapshots may only grow.
    fn accept_usage(self: *Reducer, value: std.json.Value) Error!void {
        const fields = try object(value);
        const slots = [_]struct { []const u8, *?u64 }{
            .{ "input_tokens", &self.input_tokens },
            .{ "output_tokens", &self.output_tokens },
            .{ "cache_read_input_tokens", &self.cache_read_tokens },
            .{ "cache_creation_input_tokens", &self.cache_write_tokens },
        };
        for (slots) |slot| {
            const count = try token_count(fields, slot[0]) orelse continue;
            if (slot[1].*) |prior| if (count < prior) return error.InvalidChunk;
            slot[1].* = count;
        }
    }

    /// Anthropic input_tokens excludes cached prefix tokens; reirin input
    /// counts the whole prompt, with cache portions reported separately.
    fn total_usage(self: *const Reducer) Error!types.Usage {
        const input = if (self.input_tokens) |base| blk: {
            const cached = std.math.add(u64, self.cache_read_tokens orelse 0, self.cache_write_tokens orelse 0) catch return error.InvalidChunk;
            break :blk std.math.add(u64, base, cached) catch return error.InvalidChunk;
        } else null;
        return .{ .input_tokens = input, .output_tokens = self.output_tokens, .cache_read_tokens = self.cache_read_tokens, .cache_write_tokens = self.cache_write_tokens };
    }

    /// Caller owns the replay envelope, or null when no thinking was produced.
    fn replay_state(self: *const Reducer) (Error || std.Io.Writer.Error)!?[]u8 {
        var any = false;
        for (self.blocks.items) |block| any = any or block.kind == .thinking or block.kind == .redacted_thinking;
        if (!any) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try out.writer.writeAll("{\"" ++ replay_content_field ++ "\":[");
        var first = true;
        for (self.blocks.items) |block| {
            switch (block.kind) {
                .text, .tool_use => continue,
                .thinking => {
                    if (!first) try out.writer.writeByte(',');
                    try out.writer.writeAll("{\"type\":\"thinking\",\"thinking\":");
                    try std.json.Stringify.value(block.text.items, .{}, &out.writer);
                    try out.writer.writeAll(",\"signature\":");
                    try std.json.Stringify.value(block.signature.items, .{}, &out.writer);
                },
                .redacted_thinking => {
                    if (!first) try out.writer.writeByte(',');
                    try out.writer.writeAll("{\"type\":\"redacted_thinking\",\"data\":");
                    try std.json.Stringify.value(block.text.items, .{}, &out.writer);
                },
            }
            try out.writer.writeByte('}');
            first = false;
        }
        try out.writer.writeAll("],\"" ++ association_field ++ "\":[");
        for (self.tools.items, 0..) |tool, index| {
            if (index != 0) try out.writer.writeByte(',');
            try std.json.Stringify.value(tool.id.?, .{}, &out.writer);
        }
        try out.writer.writeAll("]}");
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
    }

    /// A stop_reason (with or without message_stop) is a normal terminal; EOF,
    /// message_stop, or a stop_reason over an open block without one is an
    /// interruption (`finish_reason = null`), and an error event is
    /// `.provider_error`. Both keep accepted partial text and only tool calls
    /// whose block stopped. max_tokens/refusal remain explicit errors.
    /// Results use stream_provider.Result.deinit.
    pub fn finish(self: *Reducer, cancelled: bool) Error!stream_provider.Result {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase == .closed) return error.StreamClosed;
        const failed = self.failure_detail != null;
        const reason: ?types.ProviderFinishReason = if (failed) .provider_error else self.stop_reason;
        const settled = !failed and reason != null;
        if (settled) {
            if (self.refused) return error.Refused;
            if (reason.? == .length) return error.OutputTruncated;
            if ((reason.? == .tool_calls) != (self.tools.items.len != 0)) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
        } else {
            var index: usize = 0;
            while (index < self.tools.items.len) {
                if (self.tools.items[index].complete) {
                    index += 1;
                    continue;
                }
                self.tools.items[index].deinit(self.alloc);
                _ = self.tools.orderedRemove(index);
            }
        }
        const usage_value = try self.total_usage();
        // Unsettled thinking is not replayed: the retry starts a new response.
        const provider_state = if (!settled) null else self.replay_state() catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |failure| return failure,
        };
        errdefer if (provider_state) |state| mem_utils.free(self.alloc, state);
        var calls: std.ArrayList(types.ToolCall) = .empty;
        errdefer {
            for (calls.items) |call| {
                mem_utils.free(self.alloc, call.id);
                mem_utils.free(self.alloc, call.name);
                mem_utils.free(self.alloc, call.arguments_json);
                if (call.native) |native| mem_utils.free(self.alloc, native.raw_json);
            }
            calls.deinit(self.alloc);
        }
        try calls.ensureTotalCapacityPrecise(self.alloc, self.tools.items.len);
        for (self.tools.items) |*tool| {
            const arguments = try tool.arguments.toOwnedSlice(self.alloc);
            calls.appendAssumeCapacity(.{ .id = tool.id.?, .name = tool.name.?, .arguments_json = arguments, .native = tool.native, .argument_integrity = tool.classified.integrity, .argument_diagnostic = tool.classified.diagnostic });
            tool.id = null;
            tool.name = null;
            tool.native = null;
        }
        const content = if (self.content.items.len != 0) try self.content.toOwnedSlice(self.alloc) else null;
        errdefer if (content) |text| mem_utils.free(self.alloc, text);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        const generation_id = self.generation_id;
        self.generation_id = null;
        const failure_detail = self.failure_detail;
        self.failure_detail = null;
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{
                .content = content,
                .tool_calls = owned_calls,
                .generation_id = generation_id,
                .finish_reason = reason,
                .usage = usage_value,
                .provider_state_json = provider_state,
                .provider_failure_detail = failure_detail,
                .provider_failure_cause = self.failure_cause,
            },
            .ownership = .owned,
            .usage = .{ .unavailable = .possibly_billed },
        } };
    }
};

fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidChunk;
}

fn string(value: std.json.Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidChunk;
}

fn non_null(fields: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const value = fields.get(key) orelse return null;
    return if (value == .null) null else value;
}

fn integer(value: std.json.Value) Error!i64 {
    return switch (value) {
        .integer => value.integer,
        .number_string => std.fmt.parseInt(i64, value.number_string, 10) catch error.InvalidChunk,
        else => error.InvalidChunk,
    };
}

fn index_value(value: std.json.Value) Error!usize {
    return std.math.cast(usize, try integer(value)) orelse error.InvalidChunk;
}

fn token_count(fields: std.json.ObjectMap, key: []const u8) Error!?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, try integer(value)) orelse error.InvalidChunk;
}

/// Thin stream consumer, not a transport. Stops at message_stop or an error
/// event without waiting for EOF. `credential` is masked out of error details.
pub fn consume_stream(alloc: Allocator, source: *std.Io.Reader, request: stream_provider.RequestData, limits: Limits, events: ?stream_provider.EventSink, cancel_flag: *const std.atomic.Value(bool), credential: ?[]const u8) anyerror!stream_provider.Result {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    var reducer = try Reducer.init(alloc, request, limits);
    defer reducer.deinit();
    reducer.credential = credential;
    var framing = sse.Reader{ .max_event_bytes = limits.event_bytes, .first_event_ms = if (request.telemetry_evidence) |evidence| &evidence.first_event_ms else null };
    defer framing.deinit(alloc);
    while (true) {
        const remaining = limits.total_wire_bytes - framing.total_bytes;
        const event_limited = limits.event_bytes < remaining;
        framing.max_total_bytes = framing.total_bytes + @min(limits.event_bytes, remaining);
        const data = framing.next(alloc, source, cancel_flag) catch |err| switch (err) {
            error.StreamTooLarge => return if (event_limited) error.EventTooLarge else error.StreamTooLarge,
            else => return err,
        };
        const chunk = data orelse return reducer.finish(cancel_flag.load(.seq_cst));
        const deltas = try reducer.accept(chunk, cancel_flag.load(.seq_cst));
        if (request.telemetry_evidence) |evidence| {
            if (deltas.content) |text| evidence.observeToken(text);
            if (deltas.reasoning) |text| evidence.observeToken(text);
            if (deltas.tool_input) |text| evidence.observeToken(text);
        }
        if (events) |sink| {
            if (deltas.reasoning) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .reasoning_delta = text });
            }
            if (deltas.content) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .content_delta = text });
            }
            if (deltas.tool_input) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .tool_input_delta = text });
            }
            if (deltas.tool_started) |tool| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .tool_started = .{ .id = tool.id, .name = tool.name, .arguments_json = tool.arguments_json } });
            }
        }
        if (reducer.phase == .done) return reducer.finish(cancel_flag.load(.seq_cst));
    }
}

const test_functions = [_]model_tool_schema.FunctionSchema{
    .{ .name = "read_file", .description = "Read a file.", .input_schema = .{
        .properties = &.{.{ .name = "path", .json_type = .string }},
        .required = &.{"path"},
        .additional_properties = false,
    } },
    .{ .name = "shell", .description = "Run a command.", .input_schema = .{
        .properties = &.{.{ .name = "command", .json_type = .string }},
        .required = &.{"command"},
    } },
};

fn test_provider() model_provider.ProviderId {
    var provider = model_provider.parse("claude").?;
    provider.configured.binding = @splat(7);
    return provider;
}

fn test_request() stream_provider.RequestData {
    return .{
        .model = "claude-sonnet-4-5",
        .instructions = &.{ .{ .role = .system, .content = "first" }, .{ .role = .system, .content = "second" } },
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tools = .{ .advertised_names = &.{ "read_file", "shell" }, .advertised_functions = &test_functions },
        .tool_choice = .auto,
        .provider_options = .{},
    };
}

const test_system = ",\"system\":[{\"type\":\"text\",\"text\":\"first\"},{\"type\":\"text\",\"text\":\"second\",\"cache_control\":{\"type\":\"ephemeral\"}}]";
const test_tools_wire = ",\"tools\":[{\"name\":\"read_file\",\"description\":\"Read a file.\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"additionalProperties\":false,\"required\":[\"path\"]}},{\"name\":\"shell\",\"description\":\"Run a command.\",\"input_schema\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]},\"cache_control\":{\"type\":\"ephemeral\"}}]";

test "anthropic cache breakpoints mark stable system, tools, and latest turn within the limit" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.messages = &.{
        .{ .role = .user, .content = "one" },
        .{ .role = .assistant, .content = "reply" },
        .{ .role = .user, .content = "two" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const marked = struct {
        fn check(value: std.json.Value) bool {
            const control = value.object.get("cache_control") orelse return false;
            return std.mem.eql(u8, control.object.get("type").?.string, "ephemeral");
        }
    }.check;
    const system = root.get("system").?.array.items;
    for (system, 0..) |block, index| try std.testing.expectEqual(index == system.len - 1, marked(block));
    const tools = root.get("tools").?.array.items;
    for (tools, 0..) |tool, index| try std.testing.expectEqual(index == tools.len - 1, marked(tool));
    const messages = root.get("messages").?.array.items;
    for (messages, 0..) |message, turn| {
        const content = message.object.get("content").?.array.items;
        for (content, 0..) |block, index| try std.testing.expectEqual(turn == messages.len - 1 and index == content.len - 1, marked(block));
    }
    // Anthropic rejects more than four breakpoints per request.
    try std.testing.expect(std.mem.count(u8, body, "cache_control") <= 4);

    // Thinking blocks reject cache_control, so a thinking-only tail is left unmarked.
    const provider = test_provider();
    request.messages = &.{
        .{ .role = .user, .content = "one" },
        .{ .role = .assistant, .content = null, .provider_replay = .{
            .source = .{ .provider = provider, .model = "claude-sonnet-4-5" },
            .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"sig==\"}],\"_tool_call_ids\":[]}",
        } },
    };
    const thinking_tail = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(thinking_tail);
    try std.testing.expect(std.mem.find(u8, thinking_tail, "\"signature\":\"sig==\"}]}]") != null);
    try std.testing.expect(std.mem.find(u8, thinking_tail, "\"text\":\"one\",\"cache_control\"") == null);
}

test "anthropic body golden merges alternation and round trips tool_use with signed thinking" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    const calls = [_]types.ToolCall{
        .{ .id = "toolu_1", .name = "read_file", .arguments_json = " {\"path\":\"a\"}" },
        .{ .id = "toolu_2", .name = "shell", .arguments_json = "{\"command\":\"ls\"}" },
    };
    var request = test_request();
    request.messages = &.{
        .{ .role = .user, .content = "one" },
        .{ .role = .user, .content = "two" },
        .{ .role = .assistant, .content = "reading", .tool_calls = &calls, .provider_replay = .{
            .source = .{ .provider = provider, .model = "claude-sonnet-4-5" },
            .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"sig==\"},{\"type\":\"redacted_thinking\",\"data\":\"opaque\"}],\"_tool_call_ids\":[\"toolu_1\",\"toolu_2\"]}",
        } },
        .{ .role = .tool, .content = "file body", .tool_call_id = "toolu_1", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .tool, .content = "denied", .tool_call_id = "toolu_2", .tool_name = "shell", .tool_result_status = .failure },
        .{ .role = .user, .content = "continue" },
    };
    request.provider_options.reasoning = types.ReasoningEffort.literal("medium");
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":8192,\"stream\":true" ++ test_system ++
        ",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"text\",\"text\":\"two\"}]}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"sig==\"},{\"type\":\"redacted_thinking\",\"data\":\"opaque\"}," ++
        "{\"type\":\"text\",\"text\":\"reading\"},{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read_file\",\"input\":{\"path\":\"a\"}},{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"shell\",\"input\":{\"command\":\"ls\"}}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"file body\"},{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_2\",\"content\":\"denied\",\"is_error\":true},{\"type\":\"text\",\"text\":\"continue\",\"cache_control\":{\"type\":\"ephemeral\"}}]}" ++
        "]" ++ test_tools_wire ++ ",\"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"medium\"}}", body);

    // A different route strips the signed blocks and, with them, thinking;
    // effort still applies because it governs the whole response.
    var other = provider;
    other.configured.binding = @splat(9);
    const stripped = try build_request(alloc, request, .{ .provider = &other });
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "sig==") == null);
    try std.testing.expect(std.mem.find(u8, stripped, "\"thinking\":{") == null);
    try std.testing.expect(std.mem.endsWith(u8, stripped, ",\"output_config\":{\"effort\":\"medium\"}}"));
    try std.testing.expect(std.mem.find(u8, stripped, "{\"type\":\"text\",\"text\":\"reading\"},{\"type\":\"tool_use\"") != null);
    // Replay without a bound provider is never serialized.
    try std.testing.expectError(error.UnsupportedReplay, build_request(alloc, request, .{}));
}

test "anthropic tool_choice mapping and parallel control" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { choice: types.ToolChoice, mode: ToolChoiceMode = .omit, parallel: ?bool = null, single: bool = false, native: bool = false, expected: ?[]const u8 }{
        .{ .choice = .auto, .expected = null },
        .{ .choice = .auto, .mode = .send, .expected = ",\"tool_choice\":{\"type\":\"auto\"}" },
        .{ .choice = .auto, .parallel = false, .expected = ",\"tool_choice\":{\"type\":\"auto\",\"disable_parallel_tool_use\":true}" },
        .{ .choice = .auto, .parallel = true, .expected = null },
        .{ .choice = .none, .expected = ",\"tool_choice\":{\"type\":\"none\"}" },
        .{ .choice = .required, .expected = ",\"tool_choice\":{\"type\":\"any\"}" },
        .{ .choice = .required, .single = true, .parallel = false, .expected = ",\"tool_choice\":{\"type\":\"tool\",\"name\":\"read_file\",\"disable_parallel_tool_use\":true}" },
        .{ .choice = .auto, .native = true, .parallel = false, .expected = ",\"tool_choice\":{\"type\":\"auto\",\"disable_parallel_tool_use\":true}" },
        .{ .choice = .required, .native = true, .parallel = false, .expected = ",\"tool_choice\":{\"type\":\"any\",\"disable_parallel_tool_use\":true}" },
        .{ .choice = .none, .native = true, .parallel = false, .expected = ",\"tool_choice\":{\"type\":\"none\"}" },
    };
    for (cases) |case| {
        var request = test_request();
        request.tool_choice = case.choice;
        request.provider_options.parallel_tool_calls = case.parallel;
        if (case.single) request.tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = test_functions[0..1] };
        if (case.native) request.tools = .{ .computer = .anthropic_toolset };
        const body = try build_request(alloc, request, .{ .tool_choice_mode = case.mode });
        defer alloc.free(body);
        // `none` still advertises tools so tool_use history stays valid.
        try std.testing.expect(std.mem.find(u8, body, "\"tools\":[") != null);
        if (case.expected) |expected| {
            const suffix = try std.fmt.allocPrint(alloc, "}}]{s}}}", .{expected});
            defer alloc.free(suffix);
            try std.testing.expect(std.mem.endsWith(u8, body, suffix));
        } else try std.testing.expect(std.mem.find(u8, body, "tool_choice") == null);
    }
    var bare = test_request();
    bare.tools = .{};
    bare.tool_choice = .required;
    try std.testing.expectError(error.RequiredToolMissing, build_request(alloc, bare, .{}));
    var conflict = test_request();
    conflict.tools = .{ .computer = .anthropic_toolset, .additional_functions = &.{.{ .name = "computer", .description = "Conflicting tool" }} };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, conflict, .{}));
}

test "anthropic effort maps to output_config with adaptive thinking" {
    const alloc = std.testing.allocator;
    const adaptive = ",\"thinking\":{\"type\":\"adaptive\"}";
    const cases = [_]struct { effort: ?types.ReasoningEffort, choice: types.ToolChoice = .auto, expected: ?[]const u8 }{
        .{ .effort = null, .expected = null },
        .{ .effort = .auto, .expected = null },
        .{ .effort = types.ReasoningEffort.literal("none"), .expected = null },
        .{ .effort = types.ReasoningEffort.literal("minimal"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"low\"}}" },
        .{ .effort = types.ReasoningEffort.literal("low"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"low\"}}" },
        .{ .effort = types.ReasoningEffort.literal("medium"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"medium\"}}" },
        .{ .effort = types.ReasoningEffort.literal("high"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"high\"}}" },
        .{ .effort = types.ReasoningEffort.literal("xhigh"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"xhigh\"}}" },
        .{ .effort = types.ReasoningEffort.literal("max"), .expected = adaptive ++ ",\"output_config\":{\"effort\":\"max\"}}" },
        // A forced tool choice rejects thinking but still honors effort.
        .{ .effort = types.ReasoningEffort.literal("high"), .choice = .required, .expected = "}]" ++ ",\"tool_choice\":{\"type\":\"any\"},\"output_config\":{\"effort\":\"high\"}}" },
    };
    for (cases) |case| {
        var request = test_request();
        request.provider_options.reasoning = case.effort;
        request.tool_choice = case.choice;
        const body = try build_request(alloc, request, .{});
        defer alloc.free(body);
        if (case.expected) |expected| {
            try std.testing.expect(std.mem.endsWith(u8, body, expected));
        } else {
            try std.testing.expect(std.mem.find(u8, body, "\"thinking\"") == null);
            try std.testing.expect(std.mem.find(u8, body, "output_config") == null);
        }
        // Effort never shrinks max_tokens or sends a legacy budget.
        try std.testing.expect(std.mem.find(u8, body, "budget_tokens") == null);
    }
    // An unsigned assistant tool turn cannot open with thinking, so only effort goes out.
    var request = test_request();
    request.provider_options.reasoning = types.ReasoningEffort.literal("high");
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "toolu_1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .content = "ok", .tool_call_id = "toolu_1" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"thinking\"") == null);
    try std.testing.expect(std.mem.endsWith(u8, body, ",\"output_config\":{\"effort\":\"high\"}}"));
    request.provider_options.reasoning = types.ReasoningEffort.literal("bogus");
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
}

test "anthropic user images and tool result images serialize as base64 image blocks" {
    const alloc = std.testing.allocator;
    const tool_images = [_]types.ToolImage{.{ .data = @constCast("aGVsbG8"), .mime_type = @constCast("image/png"), .machine = @constCast("host-only-machine-provenance") }};
    var request = test_request();
    request.messages = &.{
        .{ .role = .user, .content = "look" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "toolu_1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .content = "shot", .tool_call_id = "toolu_1", .tool_result_status = .success, .tool_result_memory = .{ .tool_images = &tool_images } },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":[{\"type\":\"text\",\"text\":\"shot\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"aGVsbG8\"}}],\"cache_control\":{\"type\":\"ephemeral\"}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read_file\",\"input\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"machine\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "host-only-machine-provenance") == null);
}

test "anthropic JSON object option adds no native field or prompt instruction" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.messages = &.{.{ .role = .user, .content = "Judge this." }};
    for ([_][]const types.ChatMessage{ &.{}, &.{.{ .role = .system, .content = "Return JSON." }} }) |instructions| {
        request.instructions = instructions;
        request.json_object = false;
        const plain = try build_request(alloc, request, .{});
        defer alloc.free(plain);
        request.json_object = true;
        const requested = try build_request(alloc, request, .{});
        defer alloc.free(requested);
        try std.testing.expectEqualStrings(plain, requested);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, requested, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("response_format") == null);
        try std.testing.expect(parsed.value.object.get("text") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }
    const schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\"}", .{});
    defer schema.deinit();
    request.response_format = .{ .name = "answer", .description = "", .schema = schema.value };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
}

test "anthropic serializes verified images and structured response instruction" {
    const alloc = std.testing.allocator;
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\"}", .{});
    defer schema.deinit();
    var pixels = [_]u8{ 'h', 'e', 'l', 'l', 'o' };
    const verified = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    var request = test_request();
    request.instructions = &.{.{ .role = .system, .content = "inspect" }};
    request.messages = &.{.{ .role = .user, .content = "describe" }};
    request.tools = .{};
    request.tool_choice = .none;
    request.verified_images = &verified;
    request.response_format = .{ .name = "inspection", .description = "Image facts", .schema = schema.value };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":8192,\"stream\":true" ++
        ",\"system\":[{\"type\":\"text\",\"text\":\"inspect\"},{\"type\":\"text\",\"text\":\"Respond with only a JSON object (no prose, no code fences) that validates against this JSON Schema named inspection: {\\\"type\\\":\\\"object\\\"}\",\"cache_control\":{\"type\":\"ephemeral\"}}]" ++
        ",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"describe\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"aGVsbG8=\"},\"cache_control\":{\"type\":\"ephemeral\"}}]}]}", body);

    request.messages = &.{ .{ .role = .user, .content = "one" }, .{ .role = .user, .content = "two" } };
    try std.testing.expectError(error.InvalidVerifiedImagePlacement, build_request(alloc, request, .{}));
    request.messages = &.{.{ .role = .user, .content = "describe" }};
    request.response_format = .{ .name = "inspection", .description = "", .schema = .null };
    try std.testing.expectError(error.InvalidStructuredResponseSchema, build_request(alloc, request, .{}));
}

const test_transcript =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-5\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":100,\"cache_creation_input_tokens\":20,\"output_tokens\":1}}}\n\n" ++
    "event: ping\ndata: {\"type\":\"ping\"}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Let me \"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"read.\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"EqQBsig\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"enc\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Checking\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"read_file\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"README.md\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":42}}\n\n" ++
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

pub const TestEvents = struct {
    log: std.ArrayList(u8) = .empty,

    pub fn sink(self: *TestEvents) stream_provider.EventSink {
        return .{ .context = self, .emit_fn = emit };
    }

    fn emit(raw: *anyopaque, event: stream_provider.Event) !void {
        const self: *TestEvents = @ptrCast(@alignCast(raw));
        const line = switch (event) {
            .content_delta => |text| std.fmt.allocPrint(std.testing.allocator, "C:{s}\n", .{text}),
            .reasoning_delta => |text| std.fmt.allocPrint(std.testing.allocator, "R:{s}\n", .{text}),
            .tool_input_delta => |text| std.fmt.allocPrint(std.testing.allocator, "I:{s}\n", .{text}),
            .tool_started => |tool| std.fmt.allocPrint(std.testing.allocator, "T:{s}:{s}:{s}\n", .{ tool.id, tool.name, tool.arguments_json.? }),
        } catch unreachable;
        defer std.testing.allocator.free(line);
        self.log.appendSlice(std.testing.allocator, line) catch unreachable;
    }

    pub fn deinit(self: *TestEvents) void {
        self.log.deinit(std.testing.allocator);
    }
};

pub const test_transcript_events = "R:Let me \nR:read.\nC:Checking\nI:{\"path\":\nI:\"README.md\"}\nT:toolu_9:read_file:{\"path\":\"README.md\"}\n";
pub const test_transcript_replay = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"Let me read.\",\"signature\":\"EqQBsig\"},{\"type\":\"redacted_thinking\",\"data\":\"enc\"}],\"_tool_call_ids\":[\"toolu_9\"]}";
pub const test_sse_transcript = test_transcript;

test "anthropic SSE identifies a malformed proxy error without recording response content by default" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const chunk = "{\"type\":\"error\",\"error\":{\"message\":\"unsupported thinking signature\"}}";
    var source = std.Io.Reader.fixed("data: {\"type\":\"ping\"}\n\ndata: " ++ chunk ++ "\n\n");
    var evidence: stream_provider.AttemptEvidence = .{};
    var request = test_request();
    request.telemetry_evidence = &evidence;
    try std.testing.expectError(error.InvalidChunk, consume_stream(alloc, &source, request, .{}, null, &cancelled, null));
    const rejected = evidence.rejected_event.?;
    try std.testing.expectEqualStrings("error", rejected.kind);
    try std.testing.expectEqual(@as(usize, 2), rejected.ordinal);
    try std.testing.expectEqual(@as(usize, chunk.len), rejected.bytes);
    try std.testing.expectEqualStrings("", rejected.content());
}

test "anthropic SSE ignores a future event before the message" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const future_event = "event: future_event\ndata: {\"type\":\"future_event\"}\n\n";
    const first_block = std.mem.find(u8, test_transcript, "data: {\"type\":\"content_block_start\"").?;
    const wire = try std.mem.concat(alloc, u8, &.{ future_event, test_transcript[0..first_block], future_event, test_transcript[first_block..] });
    defer alloc.free(wire);
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("Checking", result.completed.completion.content.?);
}

test "anthropic SSE transcript with thinking signature and tool_use reduces to result and replay" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    for ([_]usize{ 1, 3, 64, 4096 }) |size| {
        var events: TestEvents = .{};
        defer events.deinit();
        const buffer = try alloc.alloc(u8, size);
        defer alloc.free(buffer);
        var fixed = std.Io.Reader.fixed(test_transcript);
        var source = fixed.limited(.unlimited, buffer);
        var result = try consume_stream(alloc, &source.interface, test_request(), .{}, events.sink(), &cancelled, null);
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expectEqualStrings("Checking", completion.content.?);
        try std.testing.expectEqualStrings("msg_1", completion.generation_id.?);
        try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings("toolu_9", completion.tool_calls[0].id);
        try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
        try std.testing.expectEqualDeep(types.Usage{ .input_tokens = 130, .output_tokens = 42, .cache_read_tokens = 100, .cache_write_tokens = 20 }, completion.usage);
        try std.testing.expectEqualStrings(test_transcript_replay, completion.provider_state_json.?);
        try std.testing.expectEqualStrings(test_transcript_events, events.log.items);
    }
}

test "anthropic replay keeps same-model signature-only thinking but drops another model's thinking" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    const cancelled = std.atomic.Value(bool).init(false);
    var request = test_request();
    request.model = "proxy-model-b";
    var source = std.Io.Reader.fixed(
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":1,"cache_creation":{"ephemeral_5m_input_tokens":20},"cache_creation_input_tokens":20}}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"tool-turn-signature"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":"Checking"}}
        \\
        \\data: {"type":"content_block_stop","index":1}
        \\
        \\data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"call_2720632492275361197","name":"read_file","input":{"path":"README.md"}}}
        \\
        \\data: {"type":"content_block_stop","index":2}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    );
    var result = try consume_stream(alloc, &source, request, .{}, null, &cancelled, null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualDeep(types.Usage{ .input_tokens = 30, .output_tokens = 42, .cache_write_tokens = 20 }, completion.usage);
    const previous_model: types.ProviderReplay = .{
        .source = .{ .provider = provider, .model = "proxy-model-a" },
        .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"previous-model-signature\"}],\"_tool_call_ids\":[]}",
    };
    const tool_turn: types.ProviderReplay = .{
        .source = .{ .provider = provider, .model = request.model },
        .parts_json = completion.provider_state_json.?,
    };
    request.messages = &.{
        .{ .role = .user, .content = "previous question" },
        .{ .role = .assistant, .content = "previous answer", .provider_replay = previous_model },
        .{ .role = .user, .content = "read the file" },
        .{ .role = .assistant, .content = completion.content, .tool_calls = completion.tool_calls, .provider_replay = tool_turn },
        .{ .role = .tool, .tool_call_id = "call_2720632492275361197", .content = "file contents" },
    };
    const same_model = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(same_model);
    try std.testing.expect(std.mem.find(u8, same_model, "previous-model-signature") == null);
    try std.testing.expect(std.mem.find(u8, same_model, "\"thinking\":\"\",\"signature\":\"tool-turn-signature\"") != null);
    try std.testing.expect(std.mem.find(u8, same_model, "\"tool_use_id\":\"call_2720632492275361197\"") != null);

    request.model = previous_model.source.model;
    const switched = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(switched);
    try std.testing.expect(std.mem.find(u8, switched, "tool-turn-signature") == null);
    try std.testing.expect(std.mem.find(u8, switched, "\"tool_use_id\":\"call_2720632492275361197\"") != null);
}

test "anthropic replay re-emits signed thinking first on the matching assistant tool turn" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    const cancelled = std.atomic.Value(bool).init(false);
    var source = std.Io.Reader.fixed(test_transcript);
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = "claude-sonnet-4-5" }, .parts_json = completion.provider_state_json.? };
    // Projection keeps the indivisible sequence only with all associated calls.
    try std.testing.expect((try project_replay(alloc, replay, completion.tool_calls, false, true)).?.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try project_replay(alloc, replay, &.{}, false, true) == null);
    try std.testing.expect(try project_replay(alloc, replay, completion.tool_calls, true, false) == null);
    try std.testing.expect(try project_replay(alloc, null, completion.tool_calls, false, true) == null);

    var request = test_request();
    request.provider_options.reasoning = types.ReasoningEffort.literal("low");
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = completion.content, .tool_calls = completion.tool_calls, .provider_replay = replay },
        .{ .role = .tool, .content = "# readme", .tool_call_id = "toolu_9", .tool_name = "read_file" },
    };
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"Let me read.\",\"signature\":\"EqQBsig\"},{\"type\":\"redacted_thinking\",\"data\":\"enc\"},{\"type\":\"text\",\"text\":\"Checking\"},{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"read_file\",\"input\":{\"path\":\"README.md\"}}]}") != null);
    try std.testing.expect(std.mem.find(u8, body, "_tool_call_ids") == null);
    try std.testing.expect(std.mem.endsWith(u8, body, ",\"thinking\":{\"type\":\"adaptive\"},\"output_config\":{\"effort\":\"low\"}}"));

    // Tampered or mismatched envelopes fail closed instead of reaching the wire.
    for ([_][]const u8{
        "{\"content\":[],\"_tool_call_ids\":[\"toolu_9\"]}",
        "{\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"_tool_call_ids\":[\"toolu_9\"]}",
        "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\"}],\"_tool_call_ids\":[\"toolu_9\"]}",
        "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\",\"signature\":\"s\"}],\"_tool_call_ids\":[\"other\"]}",
        "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\",\"signature\":\"s\"}],\"_tool_call_ids\":[\"toolu_9\"],\"extra\":1}",
    }) |parts| {
        var tampered = request;
        const messages = [_]types.ChatMessage{ request.messages[0], .{ .role = .assistant, .content = completion.content, .tool_calls = completion.tool_calls, .provider_replay = .{ .source = replay.source, .parts_json = parts } }, request.messages[2] };
        tampered.messages = &messages;
        try std.testing.expectError(error.InvalidProviderState, build_request(alloc, tampered, .{ .provider = &provider }));
    }
}

test "anthropic replays malformed-argument recovery and permission feedback" {
    const alloc = std.testing.allocator;
    var request = test_request();
    // The runtime keeps a malformed call as "{}" beside its diagnosed error so
    // the model can reissue it; the recovery request must still serialize.
    const call: types.ToolCall = .{ .id = "toolu_1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json };
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "prompt" },
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = call.id, .tool_name = call.name, .content = "arguments were truncated", .tool_result_status = .failure },
        .{ .role = .user, .content = "feedback marker", .tool_call_id = call.id, .permission_feedback = true },
    };
    request.messages = &messages;
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const wire = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), wire.len);
    try std.testing.expectEqual(@as(usize, 0), wire[1].object.get("content").?.array.items[0].object.get("input").?.object.count());
    // The tool result and the feedback share one user turn, result first.
    const turn = wire[2].object;
    try std.testing.expectEqualStrings("user", turn.get("role").?.string);
    const blocks = turn.get("content").?.array.items;
    try std.testing.expectEqualStrings("tool_result", blocks[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("text", blocks[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("feedback marker", blocks[1].object.get("text").?.string);
    try std.testing.expect(std.mem.find(u8, body, "permission_feedback") == null);

    // Only permission feedback may carry a source call id outside a tool result.
    var spoofed = messages;
    spoofed[3].permission_feedback = false;
    request.messages = &spoofed;
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
}

test "anthropic error events settle as redacted provider failures and stop reasons are strict" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const start = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":1}}}\n\n";
    const text = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"hi\"}}\n\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n";
    const stop = "data: {\"type\":\"message_stop\"}\n\n";
    const done_tool = "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read_file\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"x\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n";
    const open_tool = "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"shell\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"comm\"}}\n\n";
    const failures = [_]struct { kind: []const u8, cause: ?types.ProviderFailureCause }{
        .{ .kind = "overloaded_error", .cause = null },
        .{ .kind = "api_error", .cause = null },
        .{ .kind = "rate_limit_error", .cause = .rate_limited },
        .{ .kind = "invalid_request_error", .cause = .non_retryable },
        .{ .kind = "authentication_error", .cause = .non_retryable },
        .{ .kind = "permission_error", .cause = .non_retryable },
        .{ .kind = "not_found_error", .cause = .non_retryable },
    };
    for (failures) |failure| {
        const wire = try std.mem.concat(alloc, u8, &.{ start ++ text ++ done_tool ++ open_tool ++ "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"", failure.kind, "\",\"message\":\"Failed sk-ant-secret\"}}\n\ndata: never read\n\n" });
        defer alloc.free(wire);
        var source = std.Io.Reader.fixed(wire);
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, "sk-ant-secret");
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expectEqual(failure.cause, completion.provider_failure_cause);
        try std.testing.expect(std.mem.find(u8, completion.provider_failure_detail.?, "sk-ant-secret") == null);
        try std.testing.expect(std.mem.startsWith(u8, completion.provider_failure_detail.?, failure.kind));
        try std.testing.expectEqualStrings("hi", completion.content.?);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings("toolu_1", completion.tool_calls[0].id);
        try std.testing.expectEqual(types.ProviderCompletionDisposition.provider_failure, types.classifyProviderCompletion(completion));
    }
    // Interruptions: EOF mid-block, message_stop without stop_reason, and a
    // stop_reason over an open block keep partial text and completed calls.
    for ([_][]const u8{
        start ++ text ++ done_tool ++ open_tool,
        start ++ text ++ done_tool ++ open_tool ++ stop,
        start ++ text ++ done_tool ++ open_tool ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
        start ++ text ++ done_tool,
        start ++ text ++ done_tool ++ open_tool ++ "data: {\"type\":\"content_block_stop\",\"index\":2}",
        start ++ text ++ done_tool ++ open_tool ++ "data: {\"type\":\"content_block_stop\",\"index\":2}\n",
        start ++ text ++ done_tool ++ open_tool ++ "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":",
    }) |wire| {
        var source = std.Io.Reader.fixed(wire);
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expect(completion.finish_reason == null);
        try std.testing.expectEqualStrings("hi", completion.content.?);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings("{\"path\":\"x\"}", completion.tool_calls[0].arguments_json);
        try std.testing.expect(completion.provider_failure_detail == null);
        try std.testing.expect(completion.provider_state_json == null);
        try std.testing.expectEqual(types.ProviderCompletionDisposition.interrupted, types.classifyProviderCompletion(completion));
    }
    {
        // A stop_reason is terminal evidence even when message_stop is lost.
        var source = std.Io.Reader.fixed(start ++ text ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}", false);
        try std.testing.expectError(error.Cancelled, reducer.finish(true));
    }
    const cases = [_]struct { wire: []const u8, failure: Error }{
        .{ .wire = start ++ text ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n" ++ stop, .failure = error.OutputTruncated },
        .{ .wire = start ++ text ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}\n\n" ++ stop, .failure = error.Refused },
        .{ .wire = start ++ text ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ++ stop, .failure = error.InconsistentFinishReason },
        .{ .wire = start ++ text ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\"}}\n\n" ++ stop, .failure = error.InvalidFinishReason },
        .{ .wire = start ++ "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"x\"}}\n\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n", .failure = error.InvalidChunk },
        .{ .wire = start ++ "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n", .failure = error.InvalidChunk },
        .{ .wire = text, .failure = error.InvalidChunk },
        .{ .wire = "data: not json\n\n", .failure = error.InvalidChunk },
        .{ .wire = "data: {\"type\":\"ping\"\n\n", .failure = error.InvalidChunk },
        .{ .wire = "data: []\n\n", .failure = error.InvalidChunk },
        .{ .wire = "data: {}\n\n", .failure = error.InvalidChunk },
        .{ .wire = "data: {\"type\":7}\n\n", .failure = error.InvalidChunk },
        .{ .wire = "data: {\"type\":\"ping\",\"type\":\"message_stop\"}\n\n", .failure = error.InvalidChunk },
        .{ .wire = start ++ "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"future_delta\"}}\n\n", .failure = error.InvalidChunk },
        .{ .wire = start ++ "data: {\"type\":\"error\",\"error\":{\"message\":\"no type\"}}\n\n", .failure = error.InvalidChunk },
    };
    for (cases) |case| {
        var source = std.Io.Reader.fixed(case.wire);
        try std.testing.expectError(case.failure, consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null));
    }
    var no_tools = test_request();
    no_tools.tool_choice = .none;
    var source = std.Io.Reader.fixed(start ++ "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"read_file\",\"input\":{}}}\n\n");
    try std.testing.expectError(error.UnexpectedToolCall, consume_stream(alloc, &source, no_tools, .{}, null, &cancelled, null));
}

test "anthropic classifies invalid tool input and emits unadvertised names for runtime recovery" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const Case = struct { name: []const u8 = "read_file", start_input: []const u8 = "{}", partial: []const []const u8 = &.{}, arguments: []const u8, integrity: types.ToolArgumentIntegrity, failure: ?types.ToolArgumentDiagnostic.Failure = null };
    for ([_]Case{
        .{ .partial = &.{"{\"path\":"}, .arguments = "{}", .integrity = .malformed_json, .failure = .truncated },
        .{ .partial = &.{"{\"x\":1,\"x\":2}"}, .arguments = "{}", .integrity = .malformed_json, .failure = .rejected_value },
        .{ .partial = &.{"[1]"}, .arguments = "{}", .integrity = .non_object_json },
        .{ .start_input = "\"text\"", .arguments = "{}", .integrity = .non_object_json },
        .{ .name = "not_advertised", .partial = &.{"{\"a\":1}"}, .arguments = "{\"a\":1}", .integrity = .valid },
        .{ .partial = &.{ "{\"path\":\"a\\", "\"b\"}" }, .arguments = "{\"path\":\"a\\\"b\"}", .integrity = .valid },
        .{ .partial = &.{ "{\"path\":\"\\uD8", "3D\\uDE", "00\"}" }, .arguments = "{\"path\":\"\\uD83D\\uDE00\"}", .integrity = .valid },
    }) |case| {
        var wire: std.Io.Writer.Allocating = .init(alloc);
        defer wire.deinit();
        try wire.writer.print("data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\"}}}}\n\ndata: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"{s}\",\"input\":{s}}}}}\n\n", .{ case.name, case.start_input });
        for (case.partial) |partial| {
            try wire.writer.writeAll("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":");
            try std.json.Stringify.value(partial, .{}, &wire.writer);
            try wire.writer.writeAll("}}\n\n");
        }
        try wire.writer.writeAll("data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n");
        var events: TestEvents = .{};
        defer events.deinit();
        var source = std.Io.Reader.fixed(wire.written());
        var result = try consume_stream(alloc, &source, test_request(), .{}, events.sink(), &cancelled, null);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("toolu_1", calls[0].id);
        try std.testing.expectEqualStrings(case.name, calls[0].name);
        try std.testing.expectEqualStrings(case.arguments, calls[0].arguments_json);
        try std.testing.expectEqual(case.integrity, calls[0].argument_integrity);
        if (case.failure) |failure| {
            try std.testing.expectEqual(failure, calls[0].argument_diagnostic.?.failure);
        } else try std.testing.expect(calls[0].argument_diagnostic == null);
        // The streamed start carries only assembled, classified arguments.
        const started = try std.fmt.allocPrint(alloc, "T:toolu_1:{s}:{s}\n", .{ case.name, case.arguments });
        defer alloc.free(started);
        try std.testing.expect(std.mem.endsWith(u8, events.log.items, started));
    }
}

test "anthropic reducer enforces content arguments tool reasoning and wire limits" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const cases = [_]struct { limits: Limits, failure: Error }{
        .{ .limits = .{ .content_bytes = 7 }, .failure = error.ContentTooLarge },
        .{ .limits = .{ .arguments_bytes = 19 }, .failure = error.ArgumentsTooLarge },
        .{ .limits = .{ .reasoning_bytes = test_transcript_replay.len - 1 }, .failure = error.ReplayTooLarge },
        .{ .limits = .{ .identity_bytes = 6 }, .failure = error.IdentityTooLarge },
        .{ .limits = .{ .tool_calls = 0 }, .failure = error.TooManyTools },
        .{ .limits = .{ .events = std.mem.count(u8, test_transcript, "\n\n") - 1 }, .failure = error.TooManyEvents },
        .{ .limits = .{ .event_bytes = 64 }, .failure = error.EventTooLarge },
        .{ .limits = .{ .total_wire_bytes = test_transcript.len - 1 }, .failure = error.StreamTooLarge },
    };
    for (cases) |case| {
        var source = std.Io.Reader.fixed(test_transcript);
        try std.testing.expectError(case.failure, consume_stream(alloc, &source, test_request(), case.limits, null, &cancelled, null));
    }
    var source = std.Io.Reader.fixed(test_transcript);
    var exact = try consume_stream(alloc, &source, test_request(), .{
        .content_bytes = 8,
        .arguments_bytes = 20,
        .reasoning_bytes = test_transcript_replay.len,
        .identity_bytes = 7,
        .tool_calls = 1,
        .events = std.mem.count(u8, test_transcript, "\n\n"),
        .total_wire_bytes = test_transcript.len,
    }, null, &cancelled, null);
    defer exact.deinit(alloc);
    try std.testing.expectEqualStrings("Checking", exact.completed.completion.content.?);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", exact.completed.completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings(test_transcript_replay, exact.completed.completion.provider_state_json.?);
    const flag = std.atomic.Value(bool).init(true);
    var cancelled_source = std.Io.Reader.fixed(test_transcript);
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &cancelled_source, test_request(), .{}, null, &flag, null));
}

test "anthropic deltas enforce exact cumulative byte limits and reject one byte more" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { block: []const u8, prefix: ?[]const u8 = null, exact: []const u8, extra: []const u8, expected: Deltas, failure: Error }{
        .{
            .block = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"é\"}}",
            .exact = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"é\"}}",
            .extra = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}",
            .expected = .{ .content = "é" },
            .failure = error.ContentTooLarge,
        },
        .{
            .block = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"read_file\",\"input\":{}}}",
            .prefix = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"x\\\":\\\"\"}}",
            .exact = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"é\\\"}\"}}",
            .extra = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\" \"}}",
            .expected = .{ .tool_input = "é\"}" },
            .failure = error.ArgumentsTooLarge,
        },
        .{
            .block = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"é\"}}",
            .exact = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"é\"}}",
            .extra = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"x\"}}",
            .expected = .{ .reasoning = "é" },
            .failure = error.ReplayTooLarge,
        },
        .{
            .block = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"é\"}}",
            .exact = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"é\"}}",
            .extra = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"x\"}}",
            .expected = .{},
            .failure = error.ReplayTooLarge,
        },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_request(), .{ .content_bytes = 4, .arguments_bytes = 10, .reasoning_bytes = 4 });
        defer reducer.deinit();
        _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{}}", false);
        _ = try reducer.accept(case.block, false);
        if (case.prefix) |prefix| _ = try reducer.accept(prefix, false);
        try std.testing.expectEqualDeep(case.expected, try reducer.accept(case.exact, false));
        try std.testing.expectError(case.failure, reducer.accept(case.extra, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "anthropic SSE event byte limit accepts exact framing and rejects one byte over" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const wire = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}\n\n";
    for ([_]usize{ wire.len, wire.len - 1 }) |limit| {
        var source = std.Io.Reader.fixed(wire);
        if (limit == wire.len) {
            var result = try consume_stream(alloc, &source, test_request(), .{ .event_bytes = limit }, null, &cancelled, null);
            defer result.deinit(alloc);
            try std.testing.expectEqualStrings("m", result.completed.completion.generation_id.?);
            try std.testing.expectEqual(types.ProviderCompletionDisposition.interrupted, types.classifyProviderCompletion(result.completed.completion));
        } else try std.testing.expectError(error.EventTooLarge, consume_stream(alloc, &source, test_request(), .{ .event_bytes = limit }, null, &cancelled, null));
    }
}

fn consume_stream_allocation_paths(alloc: Allocator, wire: []const u8, request: stream_provider.RequestData) !void {
    const cancelled = std.atomic.Value(bool).init(false);
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, request, .{}, null, &cancelled, null);
    defer result.deinit(alloc);
}

fn build_request_allocation_paths(alloc: Allocator, request: stream_provider.RequestData, options: Options) !void {
    const body = try build_request(alloc, request, options);
    defer mem_utils.free(alloc, body);
}

test "anthropic allocation failure cleanup covers serialization reduction and replay" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    // Keep every owned block kind and append growth, but omit ping, empty
    // deltas, usage-only fields, and redundant fragments from the matrix.
    const wire = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"t\",\"signature\":\"s\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"12345678\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"r\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"x\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"read_file\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"a\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n";
    try std.testing.checkAllAllocationFailures(alloc, consume_stream_allocation_paths, .{ wire, test_request() });

    // Serialization borrows a completed fixture, so its failure matrix does
    // not reallocate and reduce the whole stream at every allocation index.
    var request = test_request();
    request.provider_options.reasoning = types.ReasoningEffort.literal("low");
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "x", .tool_calls = &.{.{ .id = "t", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }}, .provider_replay = .{
            .source = .{ .provider = provider, .model = request.model },
            .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"t12345678\",\"signature\":\"s\"},{\"type\":\"redacted_thinking\",\"data\":\"r\"}],\"_tool_call_ids\":[\"t\"]}",
        } },
        .{ .role = .tool, .content = "ok", .tool_call_id = "t" },
    };
    try std.testing.checkAllAllocationFailures(alloc, build_request_allocation_paths, .{ request, Options{ .provider = &provider } });
}

const native_toolset_call: types.ToolCall = .{
    .id = "toolu_native",
    .name = "screenshot",
    .arguments_json = "{}",
    .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"type\":\"tool_use\",\"id\":\"toolu_native\",\"name\":\"screenshot\",\"toolset_name\":\"computer\",\"input\":{}}" },
};

test "anthropic native computer advertisements use the exact versioned schemas" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.instructions = &.{};
    request.tools = .{ .computer = .anthropic_toolset };
    const toolset = try build_request(alloc, request, .{});
    defer alloc.free(toolset);
    try std.testing.expectEqualStrings("{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":8192,\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\",\"cache_control\":{\"type\":\"ephemeral\"}}]}],\"tools\":[{\"type\":\"computer_toolset_20260801\",\"cache_control\":{\"type\":\"ephemeral\"}}]}", toolset);
    request.tools = .{ .computer = .anthropic_20251124, .computer_display_width = 1366, .computer_display_height = 768 };
    const legacy = try build_request(alloc, request, .{});
    defer alloc.free(legacy);
    try std.testing.expect(std.mem.endsWith(u8, legacy, ",\"tools\":[{\"type\":\"computer_20251124\",\"name\":\"computer\",\"display_width_px\":1366,\"display_height_px\":768,\"cache_control\":{\"type\":\"ephemeral\"}}]}"));
    request.tools.computer_display_width = 0;
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request.tools.computer = .openai_computer;
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
}

test "anthropic native results echo namespaces and preserve text image and failure batches" {
    const alloc = std.testing.allocator;
    const calls = [_]types.ToolCall{
        native_toolset_call,
        .{ .id = "toolu_failed", .name = "left_click", .arguments_json = "{\"coordinate\":[5,7]}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"type\":\"tool_use\",\"id\":\"toolu_failed\",\"name\":\"left_click\",\"toolset_name\":\"computer\",\"input\":{\"coordinate\":[5,7]}}" } },
        .{ .id = "toolu_skipped", .name = "type", .arguments_json = "{\"text\":\"hello\"}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"type\":\"tool_use\",\"id\":\"toolu_skipped\",\"name\":\"type\",\"toolset_name\":\"computer\",\"input\":{\"text\":\"hello\"}}" } },
        .{ .id = "toolu_custom", .name = "screenshot", .arguments_json = "{}" },
    };
    const images = [_]types.ToolImage{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }};
    var request = test_request();
    request.tools = .{ .computer = .anthropic_toolset, .additional_functions = &.{.{ .name = "screenshot", .description = "Custom tool" }} };
    request.messages = &.{
        .{ .role = .user, .content = "look" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "toolu_native", .content = "", .tool_result_status = .success, .tool_result_memory = .{ .tool_images = &images, .native = .{ .kind = .anthropic_toolset } } },
        .{ .role = .tool, .tool_call_id = "toolu_failed", .content = "Error: outside display", .tool_result_status = .failure, .tool_result_memory = .{ .native = .{ .kind = .anthropic_toolset } } },
        .{ .role = .tool, .tool_call_id = "toolu_skipped", .content = "Not executed: an earlier computer action in this turn failed.", .tool_result_status = .failure, .tool_result_memory = .{ .native = .{ .kind = .anthropic_toolset } } },
        .{ .role = .tool, .tool_call_id = "toolu_custom", .content = "custom result", .tool_result_status = .success },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_use\",\"id\":\"toolu_native\",\"name\":\"screenshot\",\"toolset_name\":\"computer\",\"input\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_use\",\"id\":\"toolu_custom\",\"name\":\"screenshot\",\"input\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_native\",\"toolset_name\":\"computer\",\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"cG5n\"}}]}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_failed\",\"toolset_name\":\"computer\",\"content\":\"Error: outside display\",\"is_error\":true}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_skipped\",\"toolset_name\":\"computer\",\"content\":\"Not executed: an earlier computer action in this turn failed.\",\"is_error\":true}") != null);
    try std.testing.expect(std.mem.find(u8, body, "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_custom\",\"content\":\"custom result\"") != null);
}

const native_test_stream =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_native\",\"role\":\"assistant\"}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_key\",\"name\":\"key\",\"toolset_name\":\"computer\",\"caller\":{\"type\":\"direct\"},\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"text\\\":\\\"Tab\\\",\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"repeat\\\":4}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_custom\",\"name\":\"key\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_shot\",\"name\":\"screenshot\",\"toolset_name\":\"computer\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "anthropic native stream preserves batch order namespaced identity and complete raw input" {
    const alloc = std.testing.allocator;
    const cancel = std.atomic.Value(bool).init(false);
    var request = test_request();
    request.tools = .{ .computer = .anthropic_toolset, .additional_functions = &.{.{ .name = "key", .description = "Custom key" }} };
    var source = std.Io.Reader.fixed(native_test_stream);
    var result = try consume_stream(alloc, &source, request, .{}, null, &cancel, null);
    defer result.deinit(alloc);
    const calls = result.completed.completion.tool_calls;
    try std.testing.expectEqual(@as(usize, 3), calls.len);
    try std.testing.expectEqualStrings("toolu_key", calls[0].id);
    try std.testing.expectEqualStrings("{\"text\":\"Tab\",\"repeat\":4}", calls[0].arguments_json);
    try std.testing.expectEqual(types.NativeComputerKind.anthropic_toolset, calls[0].native.?.kind);
    try std.testing.expectEqualStrings("{\"type\":\"tool_use\",\"id\":\"toolu_key\",\"name\":\"key\",\"toolset_name\":\"computer\",\"caller\":{\"type\":\"direct\"},\"input\":{\"text\":\"Tab\",\"repeat\":4}}", calls[0].native.?.raw_json);
    try std.testing.expectEqualStrings("toolu_custom", calls[1].id);
    try std.testing.expect(calls[1].native == null);
    try std.testing.expectEqualStrings("toolu_shot", calls[2].id);
    try std.testing.expectEqual(types.NativeComputerKind.anthropic_toolset, calls[2].native.?.kind);
    request.messages = &.{
        .{ .role = .user, .content = "continue" },
        .{ .role = .assistant, .tool_calls = calls },
        .{ .role = .tool, .tool_call_id = "toolu_key", .content = "OK", .tool_result_memory = .{ .native = .{ .kind = .anthropic_toolset } } },
        .{ .role = .tool, .tool_call_id = "toolu_custom", .content = "custom" },
        .{ .role = .tool, .tool_call_id = "toolu_shot", .content = "image unavailable", .tool_result_status = .failure, .tool_result_memory = .{ .native = .{ .kind = .anthropic_toolset } } },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, calls[0].native.?.raw_json) != null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_use_id\":\"toolu_shot\",\"toolset_name\":\"computer\",\"content\":\"image unavailable\",\"is_error\":true") != null);
}

test "anthropic legacy computer calls are native only when the legacy tool is advertised" {
    const alloc = std.testing.allocator;
    const cancel = std.atomic.Value(bool).init(false);
    const wire = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_legacy\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_legacy\",\"name\":\"computer\",\"input\":{\"action\":\"screenshot\"}}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n";
    for ([_]bool{ false, true }) |native| {
        var request = test_request();
        request.tools = if (native) .{ .computer = .anthropic_20251124 } else .{ .additional_functions = &.{.{ .name = "computer", .description = "Custom computer" }} };
        var source = std.Io.Reader.fixed(wire);
        var result = try consume_stream(alloc, &source, request, .{}, null, &cancel, null);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqual(native, calls[0].native != null);
        request.messages = &.{
            .{ .role = .user, .content = "look" },
            .{ .role = .assistant, .tool_calls = calls },
            .{ .role = .tool, .tool_call_id = "toolu_legacy", .content = "OK", .tool_result_memory = if (native) .{ .native = .{ .kind = .anthropic_20251124 } } else null },
        };
        const body = try build_request(alloc, request, .{});
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "toolset_name") == null);
    }
}

test "anthropic native namespaces are validated and never alias ordinary tool calls" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { namespace: []const u8, failure: ?Error = null }{
        .{ .namespace = "\"browser\"" },
        .{ .namespace = "7", .failure = error.InvalidChunk },
        .{ .namespace = "\"\"", .failure = error.InvalidToolName },
        .{ .namespace = "\"bad namespace\"", .failure = error.InvalidToolName },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{}}", false);
        const start = try std.mem.concat(alloc, u8, &.{ "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"screenshot\",\"input\":{},\"toolset_name\":", case.namespace, "}}" });
        defer alloc.free(start);
        if (case.failure) |failure| {
            try std.testing.expectError(failure, reducer.accept(start, false));
        } else {
            _ = try reducer.accept(start, false);
            _ = try reducer.accept("{\"type\":\"content_block_stop\",\"index\":0}", false);
            _ = try reducer.accept("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}", false);
            var result = try reducer.finish(false);
            defer result.deinit(alloc);
            const call = result.completed.completion.tool_calls[0];
            try std.testing.expectEqual(types.NativeComputerKind.anthropic_toolset, call.native.?.kind);
            try std.testing.expect(std.mem.find(u8, call.native.?.raw_json, "\"toolset_name\":\"browser\"") != null);
        }
    }
}

test "anthropic native replay rejects mismatched identity and non-object raw input" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { kind: types.NativeComputerKind = .anthropic_toolset, raw: []const u8, failure: Error = error.InvalidProviderState }{
        .{ .raw = "{\"type\":\"tool_use\",\"id\":\"other\",\"name\":\"screenshot\",\"toolset_name\":\"computer\",\"input\":{}}" },
        .{ .raw = "{\"type\":\"tool_use\",\"id\":\"toolu_native\",\"name\":\"screenshot\",\"toolset_name\":\"computer\",\"input\":[]}" },
    };
    for (cases) |case| {
        var call = native_toolset_call;
        call.native = .{ .kind = case.kind, .raw_json = case.raw };
        const calls = [_]types.ToolCall{call};
        var request = test_request();
        request.tools = .{ .computer = .anthropic_toolset };
        request.messages = &.{
            .{ .role = .user, .content = "look" },
            .{ .role = .assistant, .tool_calls = &calls },
            .{ .role = .tool, .tool_call_id = "toolu_native", .content = "OK", .tool_result_memory = .{ .native = .{ .kind = .anthropic_toolset } } },
        };
        try std.testing.expectError(case.failure, build_request(alloc, request, .{}));
    }
}

test "anthropic native streaming preserves metadata on invalid input and respects namespace limits" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{ .identity_bytes = 3 });
        defer reducer.deinit();
        _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{}}", false);
        try std.testing.expectError(error.IdentityTooLarge, reducer.accept("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"key\",\"toolset_name\":\"computer\",\"input\":{}}}", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{}}", false);
        _ = try reducer.accept("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"key\",\"toolset_name\":\"computer\",\"input\":{}}}", false);
        _ = try reducer.accept("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"text\\\":\"}}", false);
        _ = try reducer.accept("{\"type\":\"content_block_stop\",\"index\":0}", false);
        _ = try reducer.accept("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}", false);
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        const call = result.completed.completion.tool_calls[0];
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, call.argument_integrity);
        try std.testing.expectEqualStrings("{}", call.arguments_json);
        try std.testing.expectEqualStrings("{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"key\",\"toolset_name\":\"computer\",\"input\":{}}", call.native.?.raw_json);
    }
}

test "anthropic inactive native history becomes ordinary text and retains screenshot images" {
    const alloc = std.testing.allocator;
    const images = [_]types.ToolImage{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }};
    var request = test_request();
    request.messages = &.{
        .{ .role = .user, .content = "look" },
        .{ .role = .assistant, .tool_calls = &.{native_toolset_call}, .provider_replay = .{
            .source = .{ .provider = test_provider(), .model = "claude-sonnet-4-5" },
            .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"old plan\",\"signature\":\"old-signature\"}],\"_tool_call_ids\":[\"toolu_native\"]}",
        } },
        .{ .role = .tool, .tool_call_id = "toolu_native", .content = "Captured screen", .tool_result_memory = .{ .tool_images = &images, .native = .{ .kind = .anthropic_toolset } } },
    };
    for ([_]@import("../core/config/model_capabilities.zig").Computer{ .none, .anthropic_20251124 }) |computer| {
        request.tools.computer = computer;
        const body = try build_request(alloc, request, .{});
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "old-signature") == null);
        try std.testing.expect(std.mem.find(u8, body, "screenshot") != null);
        try std.testing.expect(std.mem.find(u8, body, "Captured screen") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        var image_count: usize = 0;
        for (parsed.value.object.get("messages").?.array.items) |message| {
            for (message.object.get("content").?.array.items) |block| {
                const kind = block.object.get("type").?.string;
                try std.testing.expect(!std.mem.eql(u8, kind, "tool_use") and !std.mem.eql(u8, kind, "tool_result"));
                if (std.mem.eql(u8, kind, "image")) image_count += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), image_count);
        const cancel = std.atomic.Value(bool).init(false);
        var source = std.Io.Reader.fixed("data: {\"type\":\"message_start\",\"message\":{}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
        var result = try consume_stream(alloc, &source, request, .{}, null, &cancel, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
    }
}

// ---------------------------------------------------------------- hosted web search

const web_search_contract = @import("../core/tooling/web_search_contract.zig");

/// Serializes one private Messages request offering only the hosted
/// `web_search_20250305` server tool.
pub fn write_hosted_search_request(writer: *std.Io.Writer, request: web_search_contract.HostedSearchRequest) !void {
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.print(",\"max_tokens\":{d},\"stream\":true,\"system\":[{{\"type\":\"text\",\"text\":", .{request.max_output_tokens});
    try std.json.Stringify.value(request.instructions, .{}, writer);
    try writer.writeAll("}],\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(request.query, .{}, writer);
    try writer.print("}}]}}],\"tools\":[{{\"type\":\"web_search_20250305\",\"name\":\"web_search\",\"max_uses\":{d}", .{request.max_uses});
    if (request.allowed_domains) |domains| if (domains.len > 0) {
        try writer.writeAll(",\"allowed_domains\":");
        try std.json.Stringify.value(domains, .{}, writer);
    };
    if (request.blocked_domains) |domains| if (domains.len > 0) {
        try writer.writeAll(",\"blocked_domains\":");
        try std.json.Stringify.value(domains, .{}, writer);
    };
    try writer.writeAll("}]}");
}

/// Reduces a private hosted-search Messages stream: `server_tool_use`
/// blocks announce searches, `web_search_tool_result` blocks carry their
/// sources (or an error code), text blocks become commentary, and text
/// `citations` become deduplicated cited sources with `cited_text` snippets.
pub const HostedSearchReducer = struct {
    const Entry = union(enum) {
        text: struct { text: std.ArrayList(u8) = .empty, citations: std.ArrayList(Citation) = .empty },
        result: std.ArrayList(u8),
        ignored,
    };
    const Citation = struct { url: []u8, title: ?[]u8, snippet: ?[]u8 };

    entries: std.ArrayList(Entry) = .empty,
    event_arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    web_search_requests: u32 = 0,
    stop_reason: ?[]u8 = null,
    failure: ?[]u8 = null,
    done: bool = false,
    events: usize = 0,
    bytes: usize = 0,

    const max_events: usize = 100_000;
    const max_bytes: usize = 16 * 1024 * 1024;

    pub fn deinit(self: *HostedSearchReducer, alloc: Allocator) void {
        self.event_arena.deinit();
        for (self.entries.items) |*entry| deinit_entry(alloc, entry);
        self.entries.deinit(alloc);
        if (self.stop_reason) |value| mem_utils.free(alloc, value);
        if (self.failure) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }

    fn deinit_entry(alloc: Allocator, entry: *Entry) void {
        switch (entry.*) {
            .text => |*text| {
                text.text.deinit(alloc);
                for (text.citations.items) |citation| {
                    mem_utils.free(alloc, citation.url);
                    if (citation.title) |value| mem_utils.free(alloc, value);
                    if (citation.snippet) |value| mem_utils.free(alloc, value);
                }
                text.citations.deinit(alloc);
            },
            .result => |*json| json.deinit(alloc),
            .ignored => {},
        }
    }

    fn charge(self: *HostedSearchReducer, len: usize) !void {
        if (len > max_bytes - self.bytes) return error.StreamTooLarge;
        self.bytes += len;
    }

    /// Returns true after `message_stop` or an `error` event.
    pub fn accept(self: *HostedSearchReducer, alloc: Allocator, data: []const u8) !bool {
        if (self.done) return true;
        if (self.events == max_events) return error.TooManyEvents;
        self.events += 1;
        try self.charge(data.len);
        defer _ = self.event_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        const parsed = std.json.parseFromSlice(std.json.Value, self.event_arena.allocator(), data, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        const root = try object(parsed.value);
        const kind = try string(root.get("type") orelse return error.InvalidChunk);
        if (std.mem.eql(u8, kind, "error")) {
            const failure = if (root.get("error")) |value| (if (value == .object) value.object else root) else root;
            const message = if (failure.get("message")) |value| (if (value == .string) value.string else "search failed") else "search failed";
            self.failure = try mem_utils.dupe(alloc, message);
            self.done = true;
            return true;
        }
        if (std.mem.eql(u8, kind, "message_stop")) {
            self.done = true;
            return true;
        }
        if (std.mem.eql(u8, kind, "message_start")) {
            const message = try object(root.get("message") orelse return error.InvalidChunk);
            if (non_null(message, "usage")) |usage| try self.accept_usage(usage);
            return false;
        }
        if (std.mem.eql(u8, kind, "message_delta")) {
            if (non_null(root, "delta")) |delta| if (delta == .object) if (non_null(delta.object, "stop_reason")) |reason| {
                if (self.stop_reason) |prior| mem_utils.free(alloc, prior);
                self.stop_reason = try mem_utils.dupe(alloc, try string(reason));
            };
            if (non_null(root, "usage")) |usage| try self.accept_usage(usage);
            return false;
        }
        if (std.mem.eql(u8, kind, "content_block_start")) {
            const index = try index_value(root.get("index") orelse return error.InvalidChunk);
            if (index != self.entries.items.len) return error.InvalidChunk;
            const block = try object(root.get("content_block") orelse return error.InvalidChunk);
            const block_type = try string(block.get("type") orelse return error.InvalidChunk);
            try self.entries.ensureUnusedCapacity(alloc, 1);
            if (std.mem.eql(u8, block_type, "text")) {
                var entry: Entry = .{ .text = .{} };
                errdefer deinit_entry(alloc, &entry);
                if (non_null(block, "text")) |text| try entry.text.text.appendSlice(alloc, try string(text));
                if (non_null(block, "citations")) |citations| if (citations == .array) for (citations.array.items) |citation| {
                    try append_citation(alloc, &entry.text.citations, citation);
                };
                self.entries.appendAssumeCapacity(entry);
            } else if (std.mem.eql(u8, block_type, "web_search_tool_result")) {
                var json: std.ArrayList(u8) = .empty;
                errdefer json.deinit(alloc);
                const encoded = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = block }, .{});
                defer mem_utils.free(alloc, encoded);
                try json.appendSlice(alloc, encoded);
                self.entries.appendAssumeCapacity(.{ .result = json });
            } else {
                self.entries.appendAssumeCapacity(.ignored);
            }
            return false;
        }
        if (std.mem.eql(u8, kind, "content_block_delta")) {
            const index = try index_value(root.get("index") orelse return error.InvalidChunk);
            if (index >= self.entries.items.len) return error.InvalidChunk;
            const delta = try object(root.get("delta") orelse return error.InvalidChunk);
            const delta_type = try string(delta.get("type") orelse return error.InvalidChunk);
            switch (self.entries.items[index]) {
                .text => |*text| {
                    if (std.mem.eql(u8, delta_type, "text_delta")) {
                        try text.text.appendSlice(alloc, try string(delta.get("text") orelse return error.InvalidChunk));
                    } else if (std.mem.eql(u8, delta_type, "citations_delta")) {
                        try append_citation(alloc, &text.citations, delta.get("citation") orelse return error.InvalidChunk);
                    }
                },
                else => {},
            }
            return false;
        }
        return false;
    }

    fn append_citation(alloc: Allocator, citations: *std.ArrayList(Citation), value: std.json.Value) !void {
        if (value != .object) return;
        const url_value = non_null(value.object, "url") orelse return;
        if (url_value != .string) return;
        const title = if (non_null(value.object, "title")) |title| (if (title == .string) title.string else null) else null;
        const snippet = if (non_null(value.object, "cited_text")) |cited| (if (cited == .string) cited.string else null) else null;
        try citations.ensureUnusedCapacity(alloc, 1);
        const url = try mem_utils.dupe(alloc, url_value.string);
        errdefer mem_utils.free(alloc, url);
        const owned_title = if (title) |text| try mem_utils.dupe(alloc, text) else null;
        errdefer if (owned_title) |text| mem_utils.free(alloc, text);
        const owned_snippet = if (snippet) |text| try mem_utils.dupe(alloc, text) else null;
        citations.appendAssumeCapacity(.{ .url = url, .title = owned_title, .snippet = owned_snippet });
    }

    fn accept_usage(self: *HostedSearchReducer, value: std.json.Value) Error!void {
        const fields = try object(value);
        if (try token_count(fields, "input_tokens")) |count| self.input_tokens = count;
        if (try token_count(fields, "output_tokens")) |count| self.output_tokens = count;
        if (non_null(fields, "server_tool_use")) |server| if (server == .object) {
            if (try token_count(server.object, "web_search_requests")) |count| self.web_search_requests = std.math.cast(u32, count) orelse std.math.maxInt(u32);
        };
    }

    pub fn finish(self: *HostedSearchReducer, alloc: Allocator, max_results: usize) !web_search_contract.ProviderResponse {
        if (!self.done) return error.IncompleteStream;
        var builder = web_search_contract.ResultBuilder.init(alloc, max_results);
        defer builder.deinit();
        for (self.entries.items) |entry| switch (entry) {
            .text => |text| {
                try builder.addCommentary(text.text.items);
                for (text.citations.items) |citation| try builder.addCitation(.{ .url = citation.url, .title = citation.title, .snippet = citation.snippet });
            },
            .result => |json| try add_search_result(alloc, &builder, json.items),
            .ignored => {},
        };
        if (self.failure) |message| try builder.addError(message);
        const usage: types.ToolUsage = .{ .input_tokens = self.input_tokens, .output_tokens = self.output_tokens, .web_search_requests = self.web_search_requests };
        const reason = self.stop_reason orelse if (self.failure != null) "error" else "incomplete";
        const complete = self.failure == null and (std.mem.eql(u8, reason, "end_turn") or std.mem.eql(u8, reason, "stop_sequence"));
        if (complete) return builder.finish(null, reason, usage);
        return builder.finish(.{ .stop_reason = reason, .message = "hosted web search stopped before completion" }, reason, usage);
    }

    fn add_search_result(alloc: Allocator, builder: *web_search_contract.ResultBuilder, json: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        const block = parsed.value.object;
        const id = if (block.get("tool_use_id")) |value| (if (value == .string) value.string else "web_search") else "web_search";
        const content = block.get("content") orelse return builder.addSearch(id, &.{});
        if (content == .object) {
            const code = if (content.object.get("error_code")) |value| (if (value == .string) value.string else "unknown") else "unknown";
            const message = try std.fmt.allocPrint(alloc, "hosted web search failed: {s}", .{code});
            defer mem_utils.free(alloc, message);
            return builder.addError(message);
        }
        if (content != .array) return builder.addSearch(id, &.{});
        var views: std.ArrayList(web_search_contract.SourceView) = .empty;
        defer views.deinit(alloc);
        for (content.array.items) |result| {
            if (result != .object) continue;
            const url = result.object.get("url") orelse continue;
            if (url != .string) continue;
            const title = if (result.object.get("title")) |value| (if (value == .string) value.string else null) else null;
            try views.append(alloc, .{ .url = url.string, .title = title });
        }
        try builder.addSearch(id, views.items);
    }
};

test "anthropic hosted search request carries the web_search_20250305 server tool" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const blocked = [_][]const u8{"example.com"};
    try write_hosted_search_request(&out.writer, .{
        .model = "claude-sonnet-4-5",
        .instructions = "Research.",
        .query = "zig release",
        .blocked_domains = &blocked,
        .max_uses = 4,
        .max_output_tokens = 2048,
    });
    try std.testing.expectEqualStrings(
        \\{"model":"claude-sonnet-4-5","max_tokens":2048,"stream":true,"system":[{"type":"text","text":"Research."}],"messages":[{"role":"user","content":[{"type":"text","text":"zig release"}]}],"tools":[{"type":"web_search_20250305","name":"web_search","max_uses":4,"blocked_domains":["example.com"]}]}
    , out.written());
    out.clearRetainingCapacity();
    const allowed = [_][]const u8{"ziglang.org"};
    try write_hosted_search_request(&out.writer, .{ .model = "m", .instructions = "i", .query = "q q", .allowed_domains = &allowed, .max_uses = 1, .max_output_tokens = 1 });
    try std.testing.expect(std.mem.find(u8, out.written(), "\"allowed_domains\":[\"ziglang.org\"]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "blocked_domains") == null);
}

pub const test_hosted_search_events = [_][]const u8{
    \\{"type":"message_start","message":{"id":"msg_1","role":"assistant","usage":{"input_tokens":20,"output_tokens":1}}}
    ,
    \\{"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"srvtoolu_1","name":"web_search","input":{}}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"query\":\"zig release\"}"}}
    ,
    \\{"type":"content_block_stop","index":0}
    ,
    \\{"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"srvtoolu_1","content":[{"type":"web_search_result","url":"https://ziglang.org/download/","title":"Download","encrypted_content":"x"},{"type":"web_search_result","url":"ftp://bad","title":"bad"}]}}
    ,
    \\{"type":"content_block_stop","index":1}
    ,
    \\{"type":"content_block_start","index":2,"content_block":{"type":"text","text":"","citations":[]}}
    ,
    \\{"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://ziglang.org/news/","title":"News","cited_text":"Zig 0.16 released","encrypted_index":"e"}}}
    ,
    \\{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"Zig 0.16 is out."}}
    ,
    \\{"type":"content_block_stop","index":2}
    ,
    \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":30,"server_tool_use":{"web_search_requests":1}}}
    ,
    \\{"type":"message_stop"}
};

test "anthropic hosted search reducer extracts results and citations" {
    const alloc = std.testing.allocator;
    var reducer: HostedSearchReducer = .{};
    defer reducer.deinit(alloc);
    for (test_hosted_search_events, 0..) |event, index| {
        try std.testing.expectEqual(index == test_hosted_search_events.len - 1, try reducer.accept(alloc, event));
    }
    var response = try reducer.finish(alloc, 10);
    defer response.deinit(alloc);
    const items = response.content;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("srvtoolu_1", items[0].search.tool_use_id);
    try std.testing.expectEqual(@as(usize, 1), items[0].search.content.len);
    try std.testing.expectEqualStrings("Download", items[0].search.content[0].title);
    try std.testing.expectEqualStrings("Zig 0.16 is out.", items[1].commentary);
    try std.testing.expectEqualStrings("https://ziglang.org/news/", items[2].search.content[0].url);
    try std.testing.expectEqualStrings("Zig 0.16 released", items[2].search.content[0].snippet.?);
    try std.testing.expectEqual(@as(u32, 1), response.usage.?.web_search_requests);
    try std.testing.expectEqual(@as(u64, 30), response.usage.?.output_tokens);
    try std.testing.expectEqualStrings("end_turn", response.stop_reason.?);
}

test "anthropic hosted search reducer maps search errors and pause_turn" {
    const alloc = std.testing.allocator;
    var reducer: HostedSearchReducer = .{};
    defer reducer.deinit(alloc);
    for ([_][]const u8{
        \\{"type":"message_start","message":{"usage":{"input_tokens":1}}}
        ,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"web_search_tool_result","tool_use_id":"s","content":{"type":"web_search_tool_result_error","error_code":"max_uses_exceeded"}}}
        ,
        \\{"type":"message_delta","delta":{"stop_reason":"pause_turn"}}
        ,
        \\{"type":"message_stop"}
    }) |event| _ = try reducer.accept(alloc, event);
    var response = try reducer.finish(alloc, 10);
    defer response.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, response.content[0].error_text, "max_uses_exceeded") != null);
    try std.testing.expectEqualStrings("pause_turn", response.content[1].terminal_incomplete.stop_reason);
}

test "anthropic SSE reducer does not accumulate per-event JSON ASTs in an arena allocator" {
    var stream_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer stream_arena.deinit();
    const alloc = stream_arena.allocator();
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    _ = try reducer.accept("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}", false);
    _ = try reducer.accept("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}", false);
    for (0..1000) |_| {
        _ = try reducer.accept("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"a\"}}", false);
    }
    _ = try reducer.accept("{\"type\":\"content_block_stop\",\"index\":0}", false);
    _ = try reducer.accept("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}", false);
    _ = try reducer.accept("{\"type\":\"message_stop\"}", false);
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1000), result.completed.completion.content.?.len);
    // Without per-event scratch isolation, 1000 JSON ASTs would exceed 500 KiB.
    try std.testing.expect(stream_arena.queryCapacity() < 64 * 1024);
}
