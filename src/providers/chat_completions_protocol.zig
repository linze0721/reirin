const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse = @import("sse.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const model_provider = @import("../core/config/model_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;

pub const ToolChoiceMode = configured_provider.ToolChoiceMode;
pub const Options = struct {
    tool_choice_mode: ToolChoiceMode = .omit,
    /// Borrowed only during serialization; includes the configured authority binding.
    provider: ?*const model_provider.ProviderId = null,
    /// Borrowed OpenAI cache-routing hint; null omits the field.
    prompt_cache_key: ?[]const u8 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    max_tokens: ?u32 = null,
};

pub const Error = error{
    OutOfMemory,
    InvalidProviderPrompt,
    InvalidModel,
    UnsupportedProviderOption,
    UnsupportedVision,
    InvalidVerifiedImagePlacement,
    InvalidStructuredResponseSchema,
    UnsupportedReplay,
    InvalidProviderState,
    ReplayTooLarge,
    UnsupportedToolProvenance,
    InvalidOutputLimit,
    InvalidToolSelection,
    InvalidToolSchema,
    InvalidToolCallId,
    InvalidToolName,
    InvalidToolArguments,
    InvalidToolHistory,
    ImageUnavailable,
    RequiredToolMissing,
    UnexpectedToolCall,
    InvalidChunk,
    ConflictingIdentity,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    StreamClosed,
    OutputTruncated,
    ContentFiltered,
    Refused,
    EventTooLarge,
    StreamTooLarge,
    TooManyEvents,
    TooManyTools,
    IdentityTooLarge,
    ArgumentsTooLarge,
    ContentTooLarge,
    JsonTooDeep,
    Cancelled,
    ReadFailed,
};

const max_selected_tools = 256;
const max_name_bytes = 128;
const max_history_arguments_bytes = types.ToolCall.max_arguments_bytes;
const max_json_depth = 64;

pub const Function = struct {
    name: []const u8,
    description: []const u8,
    schema: union(enum) {
        builtin: model_tool_schema.ObjectSchema,
        dynamic: std.json.Value,
    },
};

fn contains_name(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

pub fn validate_name(name: []const u8) Error!void {
    if (name.len == 0 or name.len > max_name_bytes) return error.InvalidToolName;
    // reirin advertises dotted built-in names as well as MCP names. Keep those
    // literal identities; do not invent aliases that core cannot resolve.
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return error.InvalidToolName;
}

fn append_function(alloc: Allocator, functions: *std.ArrayList(Function), function: Function) Error!void {
    try validate_name(function.name);
    if (functions.items.len == max_selected_tools) return error.TooManyTools;
    for (functions.items) |prior| if (std.mem.eql(u8, prior.name, function.name)) return error.InvalidToolSelection;
    try functions.append(alloc, function);
}

// Provider-native advertisements are not Chat Completions function tools.
// Omit only registered provider-executed tools; missing ordinary schemas fail.
pub fn select_functions(alloc: Allocator, tools: stream_provider.ToolSelection, choice: types.ToolChoice) Error!std.ArrayList(Function) {
    var functions: std.ArrayList(Function) = .empty;
    errdefer functions.deinit(alloc);
    if (choice == .none) return functions;
    if (tools.advertised_names.len > max_selected_tools or tools.advertised_functions.len > max_selected_tools or tools.additional_functions.len > max_selected_tools or tools.selected_dynamic.len > max_selected_tools) return error.TooManyTools;
    for (tools.advertised_names) |name| {
        const function = tools.advertisedFunction(name) orelse {
            const registered = tools.registry.lookup(name) orelse return error.InvalidToolSelection;
            if (registered.provider_executed) continue;
            return error.InvalidToolSelection;
        };
        // A repeated definition must not be selected by accidental first match.
        var matches: usize = 0;
        for (tools.advertised_functions) |candidate| if (std.mem.eql(u8, candidate.name, name)) {
            matches += 1;
        };
        if (matches != 1) return error.InvalidToolSelection;
        try append_function(alloc, &functions, .{ .name = name, .description = function.description, .schema = .{ .builtin = function.input_schema } });
    }
    for (tools.additional_functions) |function| {
        if (contains_name(tools.advertised_names, function.name)) continue;
        try append_function(alloc, &functions, .{ .name = function.name, .description = function.description, .schema = .{ .builtin = function.input_schema } });
    }
    var schema_budget: SchemaBudget = .{};
    for (tools.selected_dynamic) |function| {
        if (contains_name(tools.advertised_names, function.name)) continue;
        if (function.input_schema != .object) return error.InvalidToolSchema;
        try validate_dynamic_schema(function.input_schema, 0, &schema_budget);
        try append_function(alloc, &functions, .{ .name = function.name, .description = function.description, .schema = .{ .dynamic = function.input_schema } });
    }
    if (choice == .required and functions.items.len == 0) return error.RequiredToolMissing;
    return functions;
}

const SchemaBudget = struct {
    nodes: usize = 16 * 1024,
    string_bytes: usize = 1024 * 1024,

    fn consume_string(self: *SchemaBudget, text: []const u8) Error!void {
        if (text.len > self.string_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidToolSchema;
        self.string_bytes -= text.len;
    }
};

fn validate_dynamic_schema(value: std.json.Value, depth: usize, budget: *SchemaBudget) Error!void {
    if (depth > max_json_depth) return error.JsonTooDeep;
    if (budget.nodes == 0) return error.InvalidToolSchema;
    budget.nodes -= 1;
    switch (value) {
        .object => |fields| {
            var iterator = fields.iterator();
            while (iterator.next()) |entry| {
                try budget.consume_string(entry.key_ptr.*);
                try validate_dynamic_schema(entry.value_ptr.*, depth + 1, budget);
            }
        },
        .array => |items| for (items.items) |item| try validate_dynamic_schema(item, depth + 1, budget),
        .string => |text| try budget.consume_string(text),
        .number_string => return error.InvalidToolSchema,
        .float => |number| if (!std.math.isFinite(number)) return error.InvalidToolSchema,
        .integer, .bool, .null => {},
    }
}

fn validate_request(request: stream_provider.RequestData) Error!void {
    // Validate the instruction lane without applying the agent's history policy
    // to typed Chat Completions input, whose wire format also supports system rows.
    try stream_provider.validate_prompt_lanes(request.instructions, &.{});
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.fast) return error.UnsupportedProviderOption;
    if (request.json_object and request.response_format != null) return error.UnsupportedProviderOption;
    if (request.response_format) |format| if (format.schema != .object) return error.InvalidStructuredResponseSchema;
    // The look tool runs through a separate provider request; inline image
    // content on user and tool-result messages serializes natively below.
    if (request.vision_mode != .unavailable) return error.UnsupportedVision;
    // Verified snapshots come only from the look executor's single-turn
    // structured request; they attach to its one user message.
    if (request.verified_images) |images| if (images.len != 0 and (request.messages.len != 1 or
        request.messages[0].role != .user or request.messages[0].images.len != 0)) return error.InvalidVerifiedImagePlacement;
    for (request.messages) |message| {
        if (message.images.len != 0 and message.role != .user) return error.InvalidProviderPrompt;
        if (message.provider_replay != null and message.role != .assistant) return error.InvalidProviderState;
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolHistory;
        // Permission feedback keeps its source call id for local memory only;
        // it serializes as plain user text.
        if (message.role != .tool and message.tool_call_id != null and
            !(message.role == .user and message.permission_feedback)) return error.InvalidToolHistory;
        if (message.role != .assistant and message.content == null) return error.InvalidProviderPrompt;
        if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) return error.InvalidProviderPrompt;
    }
}

pub fn check_json_depth(text: []const u8) Error!void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                if (depth == max_json_depth) return error.JsonTooDeep;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
}

/// Caller owns the bounded diagnostic. Normalize JSON before masking so later
/// diagnostic decoding cannot restore an escaped credential.
pub fn redact_error_detail(alloc: Allocator, raw: []const u8, credential: []const u8) Allocator.Error![]u8 {
    if (raw.len > 64 * 1024 or credential.len > 16 * 1024) return mem_utils.dupe(alloc, "Provider error details exceeded the local limit");
    check_json_depth(raw) catch return mem_utils.dupe(alloc, "Provider error details exceeded the nesting limit");
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const json_shaped = trimmed.len != 0 and (trimmed[0] == '{' or trimmed[0] == '[' or trimmed[0] == '"');
    var parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => if (json_shaped) return mem_utils.dupe(alloc, "Provider error details could not be decoded") else null,
    };
    defer if (parsed) |*value| value.deinit();
    const detail = if (parsed) |value| try std.json.Stringify.valueAlloc(alloc, value.value, .{}) else try mem_utils.dupe(alloc, raw);
    if (detail.len > 64 * 1024) {
        defer mem_utils.free(alloc, detail);
        return mem_utils.dupe(alloc, "Provider error details exceeded the local limit");
    }
    errdefer mem_utils.free(alloc, detail);
    try mask_wire_credential(alloc, detail, credential);
    return detail;
}

/// Mask both literal and JSON-escaped credentials in diagnostic bytes.
pub fn mask_wire_credential(alloc: Allocator, detail: []u8, credential: []const u8) Allocator.Error!void {
    const encoded = try std.json.Stringify.valueAlloc(alloc, credential, .{});
    defer mem_utils.free(alloc, encoded);
    mask_error_bytes(detail, encoded[1 .. encoded.len - 1]);
    mask_error_bytes(detail, credential);
}

fn mask_error_bytes(detail: []u8, value: []const u8) void {
    if (value.len == 0) return;
    var remaining = detail;
    while (std.mem.find(u8, remaining, value)) |index| {
        @memset(remaining[index..][0..value.len], '*');
        remaining = remaining[index + value.len ..];
    }
}

/// Owned, bounded `code: message` (or just `code` when both match) for
/// `provider_failure_detail`. Mask credentials before bounding to avoid leaks.
pub fn stream_failure_detail(alloc: Allocator, code: []const u8, message: []const u8, credential: ?[]const u8) Allocator.Error![]u8 {
    const text = if (std.mem.eql(u8, code, message))
        try mem_utils.dupe(alloc, code)
    else
        try std.fmt.allocPrint(alloc, "{s}: {s}", .{ code, message });
    defer mem_utils.free(alloc, text);
    if (credential) |value| mask_error_bytes(text, value);
    const bounded = types.ModelFailureDiagnostic.init(text);
    return mem_utils.dupe(alloc, bounded.view());
}

/// Maps an in-stream provider error code/type to the runtime recovery cause:
/// rate limits pace, request/credential/permission/lookup errors stop, and
/// everything else (overload, server, unknown) stays retryable.
pub fn stream_failure_cause(code: []const u8) ?types.ProviderFailureCause {
    if (std.mem.eql(u8, code, "429")) return .rate_limited;
    for ([_][]const u8{ "400", "401", "403", "404", "413" }) |status| if (std.mem.eql(u8, code, status)) return .non_retryable;
    for ([_][]const u8{ "rate_limit", "too_many_requests" }) |prefix| if (std.ascii.startsWithIgnoreCase(code, prefix)) return .rate_limited;
    for ([_][]const u8{ "invalid_request", "invalid_prompt", "invalid_api_key", "authentication", "permission", "not_found", "model_not_found", "request_too_large", "context_length_exceeded" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(code, prefix)) return .non_retryable;
    }
    return null;
}

test "chat completions stream failure cause classifies rate limits and request errors" {
    const cases = [_]struct { []const u8, ?types.ProviderFailureCause }{
        .{ "rate_limit_exceeded", .rate_limited },
        .{ "rate_limit_error", .rate_limited },
        .{ "429", .rate_limited },
        .{ "overloaded_error", null },
        .{ "server_error", null },
        .{ "api_error", null },
        .{ "unknown_code", null },
        .{ "invalid_request_error", .non_retryable },
        .{ "authentication_error", .non_retryable },
        .{ "permission_error", .non_retryable },
        .{ "not_found_error", .non_retryable },
        .{ "401", .non_retryable },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], stream_failure_cause(case[0]));
    const detail = try stream_failure_detail(std.testing.allocator, "invalid_api_key", "key sk-secret rejected" ++ "x" ** 400, "sk-secret");
    defer std.testing.allocator.free(detail);
    try std.testing.expect(std.mem.find(u8, detail, "sk-secret") == null);
    try std.testing.expect(std.mem.startsWith(u8, detail, "invalid_api_key: key *********"));
    try std.testing.expect(detail.len <= types.ModelFailureDiagnostic.max_bytes);
}

test "chat completions error masking survives JSON and recovery decoding" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, key: []const u8 }{
        .{ .raw = "{\"error\":{\"message\":\"rejected alpha\\/beta\",\"code\":\"alpha\\/beta\"}}", .key = "alpha/beta" },
        .{ .raw = "{\"error\":{\"message\":\"rejected \\u0061lpha\"}}", .key = "alpha" },
        .{ .raw = "{\"error\":{\"message\":\"rejected alpha\\\"beta\"}}", .key = "alpha\"beta" },
        .{ .raw = "rejected alpha/beta", .key = "alpha/beta" },
    };
    for (cases) |case| {
        const detail = try redact_error_detail(alloc, case.raw, case.key);
        defer alloc.free(detail);
        const message = try @import("../core/shared/gateway_error_format.zig").formatHttpRecoveryDiagnostic(alloc, .bad_request, detail);
        defer alloc.free(message);
        try std.testing.expect(std.mem.find(u8, message, case.key) == null);
        try std.testing.expect(std.mem.find(u8, message, "rejected") != null);
    }
    const duplicate = try redact_error_detail(alloc, "{\"error\":{\"message\":\"must-not-echo alpha\\/beta\"},\"alpha/beta\":0,\"alpha\\/beta\":1}", "alpha/beta");
    defer alloc.free(duplicate);
    try std.testing.expect(std.mem.find(u8, duplicate, "must-not-echo") == null);
    const nested = "[" ** 65 ++ "\"must-not-echo\"" ++ "]" ** 65;
    const bounded = try redact_error_detail(alloc, nested, "alpha");
    defer alloc.free(bounded);
    try std.testing.expect(std.mem.find(u8, bounded, "must-not-echo") == null);
}

pub fn validate_arguments(alloc: Allocator, text: []const u8) Error!void {
    try check_json_depth(text);
    if (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, text) != .valid) return error.InvalidToolArguments;
}

pub const ClassifiedArguments = struct {
    integrity: types.ToolArgumentIntegrity = .valid,
    diagnostic: ?types.ToolArgumentDiagnostic = null,
};

/// Classifies complete model-emitted function arguments. Invalid bytes become
/// `{}` so the runtime can block the call with a paired failed result and the
/// call still replays; the diagnostic keeps positions only.
pub fn classify_arguments(alloc: Allocator, arguments: *std.ArrayList(u8)) Error!ClassifiedArguments {
    const scratch = std.heap.c_allocator;
    const integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(scratch, arguments.items);
    if (integrity == .valid) {
        try check_json_depth(arguments.items);
        return .{};
    }
    const diagnostic = if (integrity == .malformed_json) try types.ToolArgumentDiagnostic.diagnose(scratch, arguments.items) else null;
    arguments.clearRetainingCapacity();
    try arguments.appendSlice(alloc, "{}");
    return .{ .integrity = integrity, .diagnostic = diagnostic };
}

pub fn validate_history(alloc: Allocator, messages: []const types.ChatMessage) Error!void {
    var pending: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer pending.deinit(alloc);
    for (messages) |message| {
        if (message.role == .tool) {
            const id = message.tool_call_id orelse return error.InvalidToolCallId;
            const name = pending.get(id) orelse return error.InvalidToolHistory;
            if (message.tool_name) |tool_name| if (!std.mem.eql(u8, tool_name, name)) return error.InvalidToolHistory;
            _ = pending.remove(id);
            continue;
        }
        if (pending.count() != 0) return error.InvalidToolHistory;
        if (message.tool_calls.len > max_selected_tools) return error.TooManyTools;
        for (message.tool_calls) |call| {
            if (call.provenance != .reirin_local or call.provider_result != null) return error.UnsupportedToolProvenance;
            if (call.id.len == 0 or call.final_identity != .valid) return error.InvalidToolCallId;
            try validate_name(call.name);
            if (call.arguments_json.len > max_history_arguments_bytes) return error.ArgumentsTooLarge;
            try validate_arguments(alloc, call.arguments_json);
            const entry = try pending.getOrPut(alloc, call.id);
            if (entry.found_existing) return error.InvalidToolHistory;
            entry.value_ptr.* = call.name;
        }
    }
    if (pending.count() != 0) return error.InvalidToolHistory;
}

const reasoning_fields = [_][]const u8{ "reasoning", "reasoning_content" };
const association_field = "_tool_call_ids";

// The private association list never reaches the wire. Signed/encrypted metadata
// is indivisible: filtering an associated call must drop the entire sequence.
fn parse_replay(alloc: Allocator, raw: []const u8) Error!std.json.Parsed(std.json.Value) {
    if (raw.len > types.ProviderReplay.max_bytes) return error.ReplayTooLarge;
    try check_json_depth(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProviderState;
    const fields = parsed.value.object;
    var metadata_seen = false;
    var iterator = fields.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (contains_name(&reasoning_fields, key)) {
            if (value != .string and value != .null) return error.InvalidProviderState;
            metadata_seen = true;
        } else if (std.mem.eql(u8, key, "reasoning_details")) {
            if (value != .null) {
                if (value != .array) return error.InvalidProviderState;
                for (value.array.items) |item| if (item != .object) return error.InvalidProviderState;
            }
            metadata_seen = true;
        } else if (std.mem.eql(u8, key, association_field)) {
            if (value != .array or value.array.items.len > max_selected_tools) return error.InvalidProviderState;
            for (value.array.items, 0..) |id, index| {
                if (id != .string or id.string.len == 0 or id.string.len > 256) return error.InvalidProviderState;
                for (value.array.items[0..index]) |prior| if (std.mem.eql(u8, id.string, prior.string)) return error.InvalidProviderState;
            }
        } else return error.InvalidProviderState;
    }
    if (!metadata_seen or !fields.contains(association_field)) return error.InvalidProviderState;
    return parsed;
}

fn replay_calls_match(fields: std.json.ObjectMap, calls: []const types.ToolCall) bool {
    const ids = fields.get(association_field).?.array.items;
    if (ids.len != calls.len) return false;
    for (ids, calls) |id, call| if (!std.mem.eql(u8, id.string, call.id)) return false;
    return true;
}

/// Borrows the whole validated sequence or drops it; never edits opaque blocks.
pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, _: bool, reasoning: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    if (!reasoning) return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    defer parsed.deinit();
    return if (replay_calls_match(parsed.value.object, calls)) value else null;
}

fn write_replay(writer: *std.Io.Writer, alloc: Allocator, message: types.ChatMessage) (Error || std.Io.Writer.Error)!void {
    const replay = message.provider_replay orelse return;
    var parsed = try parse_replay(alloc, replay.parts_json);
    defer parsed.deinit();
    if (!replay_calls_match(parsed.value.object, message.tool_calls)) return error.InvalidProviderState;
    var fields = parsed.value.object.iterator();
    while (fields.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, association_field)) continue;
        try writer.writeByte(',');
        try std.json.Stringify.value(entry.key_ptr.*, .{}, writer);
        try writer.writeByte(':');
        try std.json.Stringify.value(entry.value_ptr.*, .{}, writer);
    }
}

/// Pure Chat Completions serialization. Caller owns the returned bytes. Model
/// IDs are opaque: no catalog lookup, prefix inference, or provider defaults.
/// `max_tokens` is sent only when explicitly set in Options; capacity metadata
/// and `max_completion_tokens` are not sent.
/// Deadline enforcement and prepared-body reuse belong to the transport owner.
pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    try validate_request(input);
    // Scratch must be independent of the request-body writer's allocator so
    // transient image snapshots, replay ASTs, and projections do not strand in
    // a caller's arena or defeat in-place growth of `out`.
    const scratch = std.heap.c_allocator;
    var projected: ?[]types.ChatMessage = null;
    if (options.provider) |provider| {
        projected = try types.projectProviderReplay(scratch, input.messages, .{ .provider = provider.*, .model = input.model });
    } else {
        for (input.messages) |message| if (message.provider_replay != null) return error.UnsupportedReplay;
    }
    defer if (projected) |messages| mem_utils.free(scratch, messages);
    var request = input;
    request.messages = projected orelse input.messages;
    try validate_history(scratch, request.messages);
    // Keep tool definitions in the cached prefix even when calls are disabled.
    var functions = try select_functions(scratch, request.tools, if (request.tool_choice == .none) .auto else request.tool_choice);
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
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

pub fn toolResultDenied(message: types.ChatMessage) Allocator.Error!bool {
    const failed = if (message.tool_result_status) |status|
        status == .failure
    else
        false;
    return failed and try tool_result_errors.toolPermissionDenialReason(message.content orelse "") != null;
}

/// Writes one OpenAI-style image_url part. `base64_data` is already encoded.
fn write_image_url_part_encoded(writer: *std.Io.Writer, media_type: []const u8, base64_data: []const u8, detail: ?stream_provider.ImageDetail) !void {
    try writer.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writer.writeAll(media_type);
    try writer.writeAll(";base64,");
    try writer.writeAll(base64_data);
    try finish_image_url_part(writer, detail);
}

fn finish_image_url_part(writer: *std.Io.Writer, detail: ?stream_provider.ImageDetail) !void {
    try writer.writeByte('"');
    if (detail) |value| {
        try writer.writeAll(",\"detail\":");
        try std.json.Stringify.value(@tagName(value), .{}, writer);
    }
    try writer.writeAll("}}");
}

/// Writes one OpenAI-style image_url part from raw bytes, encoding in chunks.
fn write_image_url_part_raw(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8, detail: ?stream_provider.ImageDetail) !void {
    try writer.writeAll("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
    try writer.writeAll(media_type);
    try writer.writeAll(";base64,");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.standard.Encoder.encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try finish_image_url_part(writer, detail);
}

/// User messages carry image attachments as content parts instead of a plain
/// string so vision-capable chat-completions models receive the pixels.
/// `verified` holds in-memory snapshots appended after the attachments.
fn write_user_content_parts(
    writer: *std.Io.Writer,
    alloc: Allocator,
    message: types.ChatMessage,
    verified: []const image_attachments.VerifiedSnapshot,
    detail: ?stream_provider.ImageDetail,
) !void {
    try writer.writeByte('[');
    var wrote_part = false;
    if (message.content) |content| {
        if (content.len > 0) {
            try writer.writeAll("{\"type\":\"text\",\"text\":");
            try std.json.Stringify.value(content, .{}, writer);
            try writer.writeByte('}');
            wrote_part = true;
        }
    }
    for (message.images) |image| {
        if (wrote_part) try writer.writeByte(',');
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch return error.ImageUnavailable;
        defer snapshot.deinit(alloc);
        try write_image_url_part_raw(writer, snapshot.media_type, snapshot.bytes, detail);
        wrote_part = true;
    }
    for (verified) |snapshot| {
        if (wrote_part) try writer.writeByte(',');
        try write_image_url_part_raw(writer, snapshot.media_type, snapshot.bytes, detail);
        wrote_part = true;
    }
    if (message.tool_result_memory) |memory| {
        for (memory.tool_images) |image| {
            if (wrote_part) try writer.writeByte(',');
            try write_image_url_part_encoded(writer, image.mime_type, image.data, detail);
            wrote_part = true;
        }
    }
    try writer.writeByte(']');
}

/// Emits retained tool-result images as one user message after a contiguous
/// run of tool messages; chat-completions tool messages cannot carry image
/// parts, and strict providers require tool messages to stay adjacent to the
/// assistant tool-call message they answer.
fn write_tool_image_follow_up(writer: *std.Io.Writer, alloc: Allocator, tool_names: []const []const u8, images: []const types.ToolImage, detail: ?stream_provider.ImageDetail) !void {
    const label = if (tool_names.len == 1)
        try std.fmt.allocPrint(alloc, "The tool \"{s}\" returned {d} image(s).", .{ tool_names[0], images.len })
    else
        try std.fmt.allocPrint(alloc, "Tool results returned {d} image(s).", .{images.len});
    defer mem_utils.free(alloc, label);
    try writer.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(label, .{}, writer);
    try writer.writeByte('}');
    for (images) |image| {
        try writer.writeByte(',');
        try write_image_url_part_encoded(writer, image.mime_type, image.data, detail);
    }
    try writer.writeAll("]}");
}

fn flush_tool_image_follow_up(
    writer: *std.Io.Writer,
    alloc: Allocator,
    count: *usize,
    pending_names: *std.ArrayList([]const u8),
    pending_images: *std.ArrayList(types.ToolImage),
    detail: ?stream_provider.ImageDetail,
) !void {
    if (pending_images.items.len == 0) return;
    if (count.* != 0) try writer.writeByte(',');
    count.* += 1;
    try write_tool_image_follow_up(writer, alloc, pending_names.items, pending_images.items, detail);
    pending_names.clearRetainingCapacity();
    pending_images.clearRetainingCapacity();
}

fn write_leading_system(writer: *std.Io.Writer, alloc: Allocator, lanes: [][]const types.ChatMessage) !usize {
    var first: []const u8 = "";
    var merged: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&merged);
    leading: for (lanes) |*lane| {
        for (lane.*, 0..) |message, index| {
            if (message.role != .system) {
                lane.* = lane.*[index..];
                break :leading;
            }
            const content = message.content orelse "";
            if (content.len == 0) continue;
            if (first.len == 0) {
                first = content;
                continue;
            }
            if (merged.written().len == 0) try merged.writer.writeAll(first);
            try merged.writer.writeAll("\n\n");
            try merged.writer.writeAll(content);
        }
        lane.* = &.{};
    }
    if (first.len == 0) return 0;
    const content = if (merged.written().len == 0) first else merged.written();
    try writer.writeAll("{\"role\":\"system\",\"content\":");
    try std.json.Stringify.value(content, .{}, writer);
    try writer.writeByte('}');
    return 1;
}

fn write_request(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, options: Options, functions: []const Function, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[");
    var lanes = [_][]const types.ChatMessage{ request.instructions, request.messages };
    var count = try write_leading_system(writer, alloc, &lanes);
    // Images from tool results buffer across each contiguous tool-message run
    // and flush as one user message when the run ends, so tool messages stay
    // adjacent to the assistant tool-call message they answer.
    var pending_names: std.ArrayList([]const u8) = .empty;
    defer pending_names.deinit(alloc);
    var pending_images: std.ArrayList(types.ToolImage) = .empty;
    defer pending_images.deinit(alloc);
    for (lanes) |lane| {
        for (lane) |message| {
            // Source validation rejects empty assistants; only stripped replay can leave one here.
            if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) continue;
            if (message.role != .tool) try flush_tool_image_follow_up(writer, alloc, &count, &pending_names, &pending_images, request.image_detail);
            if (count != 0) try writer.writeByte(',');
            count += 1;
            try writer.writeAll("{\"role\":");
            try std.json.Stringify.value(@tagName(message.role), .{}, writer);
            try writer.writeAll(",\"content\":");
            // validate_request pins verified snapshots to the sole user message.
            const verified: []const image_attachments.VerifiedSnapshot = if (message.role == .user) request.verified_images orelse &.{} else &.{};
            const inline_images = if (message.tool_result_memory) |memory| memory.tool_images.len != 0 else false;
            if (message.role == .user and (message.images.len != 0 or verified.len != 0 or inline_images)) {
                try write_user_content_parts(writer, alloc, message, verified, request.image_detail);
            } else {
                try std.json.Stringify.value(message.content, .{}, writer);
            }
            try write_replay(writer, alloc, message);
            if (message.role == .tool) {
                try writer.writeAll(",\"tool_call_id\":");
                try std.json.Stringify.value(projection.resolve(message.tool_call_id.?), .{}, writer);
            }
            if (message.tool_calls.len != 0) {
                try writer.writeAll(",\"tool_calls\":[");
                for (message.tool_calls, 0..) |call, index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.writeAll("{\"id\":");
                    try std.json.Stringify.value(projection.resolve(call.id), .{}, writer);
                    try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                    try std.json.Stringify.value(call.name, .{}, writer);
                    try writer.writeAll(",\"arguments\":");
                    try std.json.Stringify.value(call.arguments_json, .{}, writer);
                    try writer.writeAll("}}");
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('}');
            if (message.role == .tool) {
                const tool_images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
                if (tool_images.len != 0 and !try toolResultDenied(message)) {
                    try pending_names.append(alloc, message.tool_name orelse "unknown");
                    try pending_images.appendSlice(alloc, tool_images);
                }
            }
        }
        // Lane boundary: flush before the next lane starts.
        try flush_tool_image_follow_up(writer, alloc, &count, &pending_names, &pending_images, request.image_detail);
    }
    try writer.writeByte(']');
    if (functions.len != 0) {
        try writer.writeAll(",\"tools\":[");
        for (functions, 0..) |function, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.value(function.name, .{}, writer);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"parameters\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try std.json.Stringify.value(schema, .{}, writer),
            }
            try writer.writeAll("}}");
        }
        try writer.writeByte(']');
    }
    // Explicit disablement must reach the provider even without advertised tools.
    if (request.tool_choice == .none or (functions.len != 0 and options.tool_choice_mode == .send)) {
        try writer.writeAll(",\"tool_choice\":");
        try std.json.Stringify.value(@tagName(request.tool_choice), .{}, writer);
    }
    if (functions.len != 0) {
        if (request.provider_options.parallel_tool_calls) |parallel| {
            try writer.writeAll(",\"parallel_tool_calls\":");
            try std.json.Stringify.value(parallel, .{}, writer);
        }
    }
    // validate_request proved the schema is an object.
    if (request.response_format) |format| {
        try writer.writeAll(",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":");
        try std.json.Stringify.value(format.name, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(format.description, .{}, writer);
        try writer.writeAll(",\"schema\":");
        try std.json.Stringify.value(format.schema, .{}, writer);
        try writer.writeAll(",\"strict\":true}}");
    }
    if (request.json_object) try writer.writeAll(",\"response_format\":{\"type\":\"json_object\"}");
    if (options.prompt_cache_key) |key| {
        try writer.writeAll(",\"prompt_cache_key\":");
        try std.json.Stringify.value(key, .{}, writer);
    }
    if (options.temperature) |temperature| {
        try writer.writeAll(",\"temperature\":");
        try std.json.Stringify.value(temperature, .{}, writer);
    }
    if (options.top_p) |top_p| {
        try writer.writeAll(",\"top_p\":");
        try std.json.Stringify.value(top_p, .{}, writer);
    }
    if (options.max_tokens) |max_tokens| {
        try writer.writeAll(",\"max_tokens\":");
        try std.json.Stringify.value(max_tokens, .{}, writer);
    }
    if (request.provider_options.reasoning) |effort| if (effort.gatewayValue()) |label| {
        try writer.writeAll(",\"reasoning_effort\":");
        try std.json.Stringify.value(label, .{}, writer);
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

const ReasoningPart = struct {
    presence: enum { absent, null_value, value } = .absent,
    bytes: std.ArrayList(u8) = .empty,
};

/// One replayed `reasoning_details` entry. Fields keep their arrival order and
/// hold encoded JSON so numbers and nested values round-trip byte for byte.
const DetailField = struct { key_json: []u8, value_json: []u8 };

/// Streaming splits one `reasoning.text` or `reasoning.summary` block into a
/// fragment per token, each repeating `type`, `index` and `format`. Consecutive
/// fragments with the same type and index are one block: their text field is
/// concatenated and later metadata (such as a final signature) replaces earlier.
const MergeKind = enum {
    text,
    summary,

    fn of(item: std.json.ObjectMap) ?MergeKind {
        const kind = item.get("type") orelse return null;
        if (kind != .string) return null;
        if (std.mem.eql(u8, kind.string, "reasoning.text")) return .text;
        if (std.mem.eql(u8, kind.string, "reasoning.summary")) return .summary;
        return null;
    }

    fn field(self: MergeKind) []const u8 {
        return switch (self) {
            .text => "text",
            .summary => "summary",
        };
    }
};

const Detail = struct {
    fields: std.ArrayList(DetailField) = .empty,
    merge: ?struct { kind: MergeKind, index_json: []u8 } = null,
    /// Position in `fields` whose value is `text`, the escaped merged text.
    text_field: ?usize = null,
    text: std.ArrayList(u8) = .empty,

    fn deinit(self: *Detail, alloc: Allocator) void {
        for (self.fields.items) |item| {
            mem_utils.free(alloc, item.key_json);
            mem_utils.free(alloc, item.value_json);
        }
        self.fields.deinit(alloc);
        if (self.merge) |merge| mem_utils.free(alloc, merge.index_json);
        self.text.deinit(alloc);
    }

    fn serialized_len(self: *const Detail) usize {
        var len: usize = 2;
        for (self.fields.items, 0..) |item, index| {
            if (index != 0) len += 1;
            len += item.key_json.len + 1;
            len += if (self.text_field == index) self.text.items.len + 2 else item.value_json.len;
        }
        return len;
    }

    fn write(self: *const Detail, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('{');
        for (self.fields.items, 0..) |item, index| {
            if (index != 0) try w.writeByte(',');
            try w.writeAll(item.key_json);
            try w.writeByte(':');
            if (self.text_field == index) {
                try w.writeByte('"');
                try w.writeAll(self.text.items);
                try w.writeByte('"');
            } else try w.writeAll(item.value_json);
        }
        try w.writeByte('}');
    }
};

const Details = struct {
    presence: enum { absent, null_value, value } = .absent,
    items: std.ArrayList(Detail) = .empty,

    fn deinit(self: *Details, alloc: Allocator) void {
        for (self.items.items) |*item| item.deinit(alloc);
        self.items.deinit(alloc);
    }
};

const Deltas = struct {
    content: ?[]const u8 = null,
    reasoning: [2]?[]const u8 = @splat(null),
};

const Tool = struct {
    id: ?[]u8 = null,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
    /// Presentation progress: whether the start was reported, how many
    /// argument bytes were reported as input deltas, and whether the start
    /// was reported again with complete arguments.
    started: bool = false,
    reported_arguments: usize = 0,
    reported_complete_arguments: bool = false,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| mem_utils.free(alloc, id);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
    }
};

/// Single-owner, request-local state machine. No I/O, callbacks, tool execution,
/// or hidden cancellation reads. Owns all retained input (including selected
/// names) until deinit. Any accept/finish failure poisons the reducer; deinit
/// remains mandatory. A successful finish transfers independent owned results.
pub const Reducer = struct {
    alloc: Allocator,
    event_arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    limits: Limits,
    telemetry_evidence: ?*stream_provider.AttemptEvidence = null,
    choice: types.ToolChoice,
    tools: std.ArrayList(Tool) = .empty,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    usage: types.Usage = .{},
    usage_total: ?u64 = null,
    usage_final_fields: packed struct(u6) {
        input: bool = false,
        output: bool = false,
        cache_read: bool = false,
        cache_write: bool = false,
        reasoning: bool = false,
        total: bool = false,
    } = .{},
    reasoning: [2]ReasoningPart = @splat(.{}),
    reasoning_details: Details = .{},
    reasoning_bytes: usize = 0,
    refusal_seen: bool = false,
    finish_reason: ?types.ProviderFinishReason = null,
    /// Borrowed credential masked out of in-stream error details.
    credential: ?[]const u8 = null,
    failure_detail: ?[]u8 = null,
    failure_cause: ?types.ProviderFailureCause = null,
    phase: enum { receiving, finished, done, closed } = .receiving,
    event_count: usize = 0,
    json_bytes: usize = 0,

    pub fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        try validate_request(request);
        // Selection validates the advertised set; the reducer keeps no names
        // because unadvertised calls are the runtime's to reject.
        var functions = try select_functions(alloc, request.tools, request.tool_choice);
        functions.deinit(alloc);
        return .{ .alloc = alloc, .limits = limits, .choice = request.tool_choice, .telemetry_evidence = request.telemetry_evidence };
    }

    pub fn deinit(self: *Reducer) void {
        self.event_arena.deinit();
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        self.content.deinit(self.alloc);
        for (&self.reasoning) |*part| part.bytes.deinit(self.alloc);
        self.reasoning_details.deinit(self.alloc);
        if (self.generation_id) |id| mem_utils.free(self.alloc, id);
        if (self.failure_detail) |detail| mem_utils.free(self.alloc, detail);
        self.* = undefined;
    }

    /// Accepts one already-framed data event. Presentation slices borrow reducer
    /// storage, not parsed JSON, until the next mutation or deinit. JSON-only
    /// callers must also bound framing wire; consume_stream includes comments.
    pub fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase == .closed or self.phase == .done) return error.StreamClosed;
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        if (std.mem.eql(u8, data, "[DONE]")) {
            // [DONE] without a finish_reason ends an interrupted response.
            self.phase = .done;
            return .{};
        }
        try check_json_depth(data);
        defer _ = self.event_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        const event_alloc = self.event_arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, event_alloc, data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        const root = try object(parsed.value);
        if (non_null(root, "error")) |failure| {
            try self.accept_error(failure);
            return .{};
        }
        try self.accept_identity(&self.generation_id, non_null(root, "id"), self.limits.identity_bytes);
        // The model label is informational. Some gateways report the requested
        // alias in one chunk and their internal name in the rest, so only its
        // shape is checked; ids and usage carry the stream's identity.
        if (non_null(root, "model")) |model| {
            const text = try string(model);
            if (text.len == 0) return error.InvalidChunk;
            if (text.len > configured_provider.max_model_bytes) return error.IdentityTooLarge;
            if (self.telemetry_evidence) |evidence| evidence.observeResponseModel(text);
        }
        const choices_value = root.get("choices") orelse return error.InvalidChunk;
        if (choices_value != .array) return error.InvalidChunk;
        const choices = choices_value.array.items;
        if (choices.len > 1) return error.InvalidChunk;
        if (choices.len == 0) {
            if (self.phase != .finished) return error.InvalidChunk;
            try self.accept_usage(non_null(root, "usage") orelse return error.InvalidChunk, true);
            return .{};
        }
        const choice = try object(choices[0]);
        if (try index_value(choice.get("index") orelse return error.InvalidChunk) != 0) return error.InvalidChunk;
        const delta = try object(choice.get("delta") orelse return error.InvalidChunk);
        if (self.phase == .finished) {
            const reason = try string(non_null(choice, "finish_reason") orelse return error.InconsistentFinishReason);
            if (!std.mem.eql(u8, reason, @tagName(self.finish_reason.?))) return error.InconsistentFinishReason;
            // Repeats may carry the documented nullable delta fields
            // (content, role, tool_calls) but no new output.
            var fields = delta.iterator();
            while (fields.next()) |field| {
                const value = field.value_ptr.*;
                if (std.mem.eql(u8, field.key_ptr.*, "role")) {
                    if (value != .null and (value != .string or !std.mem.eql(u8, value.string, "assistant"))) return error.InconsistentFinishReason;
                } else if (std.mem.eql(u8, field.key_ptr.*, "content")) {
                    if (value != .null and (value != .string or value.string.len != 0)) return error.InconsistentFinishReason;
                } else if (std.mem.eql(u8, field.key_ptr.*, "tool_calls")) {
                    if (value != .null) return error.InconsistentFinishReason;
                } else return error.InconsistentFinishReason;
            }
            // Servers either attach usage to the repeat or send it later in
            // the documented choice-less usage chunk; both are terminal.
            if (non_null(root, "usage")) |usage| try self.accept_usage(usage, true);
            return .{};
        }
        if (non_null(delta, "role")) |role| if (!std.mem.eql(u8, try string(role), "assistant")) return error.InvalidChunk;
        // These fields carry semantics outside this codec's text/function subset.
        for ([_][]const u8{ "function_call", "audio" }) |key| if (non_null(delta, key) != null) return error.InvalidChunk;
        const reasoning_delta = try self.accept_reasoning(delta);
        const content_start = self.content.items.len;
        if (non_null(delta, "content")) |value| try append_bounded(self.alloc, &self.content, try string(value), self.limits.content_bytes, error.ContentTooLarge);
        if (non_null(delta, "refusal")) |value| {
            const refusal = try string(value);
            self.refusal_seen = self.refusal_seen or refusal.len != 0;
        }
        if (non_null(delta, "tool_calls")) |value| try self.accept_tools(value);
        if (non_null(root, "usage")) |usage| try self.accept_usage(usage, non_null(choice, "finish_reason") != null);
        if (non_null(choice, "finish_reason")) |value| {
            const reason = try string(value);
            self.finish_reason = if (std.mem.eql(u8, reason, "stop")) .stop else if (std.mem.eql(u8, reason, "tool_calls")) .tool_calls else if (std.mem.eql(u8, reason, "length")) .length else if (std.mem.eql(u8, reason, "content_filter")) .content_filter else return error.InvalidFinishReason;
            self.phase = .finished;
        }
        return .{
            .content = if (self.content.items.len > content_start) self.content.items[content_start..] else null,
            .reasoning = reasoning_delta,
        };
    }

    fn accept_reasoning(self: *Reducer, fields: std.json.ObjectMap) Error![2]?[]const u8 {
        var deltas: [2]?[]const u8 = @splat(null);
        for (reasoning_fields, &self.reasoning, 0..) |key, *part, index| {
            const value = fields.get(key) orelse continue;
            if (value == .null) {
                if (part.presence == .absent) part.presence = .null_value;
                continue;
            }
            const text = try string(value);
            const encoded = try std.json.Stringify.valueAlloc(self.event_arena.allocator(), value, .{});
            try self.count_reasoning(encoded.len);
            const start = part.bytes.items.len;
            try part.bytes.appendSlice(self.alloc, text);
            part.presence = .value;
            if (text.len != 0) deltas[index] = part.bytes.items[start..];
        }
        if (fields.get("reasoning_details")) |value| {
            const part = &self.reasoning_details;
            if (value == .null) {
                if (part.presence == .absent) part.presence = .null_value;
            } else {
                if (value != .array) return error.InvalidChunk;
                part.presence = .value;
                for (value.array.items) |item| {
                    if (item != .object) return error.InvalidChunk;
                    try self.accept_detail(item.object);
                }
            }
        }
        return deltas;
    }

    fn accept_detail(self: *Reducer, item: std.json.ObjectMap) Error!void {
        const items = &self.reasoning_details.items;
        const event_alloc = self.event_arena.allocator();
        var index_json: ?[]u8 = null;
        const kind = MergeKind.of(item);
        if (kind != null) {
            if (item.get("index")) |index| index_json = try std.json.Stringify.valueAlloc(event_alloc, index, .{});
        }
        if (index_json) |bytes| {
            if (items.items.len != 0) {
                const last = &items.items[items.items.len - 1];
                if (last.merge) |merge| {
                    if (merge.kind == kind.? and std.mem.eql(u8, merge.index_json, bytes)) {
                        const before = last.serialized_len();
                        try self.merge_detail(last, item);
                        const after = last.serialized_len();
                        if (after >= before) try self.count_reasoning(after - before) else self.reasoning_bytes -= before - after;
                        return;
                    }
                }
            }
        }
        var detail: Detail = .{};
        errdefer detail.deinit(self.alloc);
        if (index_json) |bytes| {
            const owned_index = try mem_utils.dupe(self.alloc, bytes);
            detail.merge = .{ .kind = kind.?, .index_json = owned_index };
        }
        try self.merge_detail(&detail, item);
        try self.count_reasoning(detail.serialized_len() + @intFromBool(items.items.len != 0));
        try items.append(self.alloc, detail);
    }

    /// Adds `item`'s fields to `detail`: the merge text field is appended,
    /// any other field replaces the same key or is added in arrival order.
    fn merge_detail(self: *Reducer, detail: *Detail, item: std.json.ObjectMap) Error!void {
        const event_alloc = self.event_arena.allocator();
        var entries = item.iterator();
        while (entries.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            const merged_text = if (detail.merge) |merge| std.mem.eql(u8, key, merge.kind.field()) else false;
            if (merged_text) {
                if (value != .string) return error.InvalidChunk;
                const encoded = try std.json.Stringify.valueAlloc(event_alloc, value, .{});
                if (detail.text_field == null) {
                    const key_json = try std.json.Stringify.valueAlloc(self.alloc, key, .{});
                    errdefer mem_utils.free(self.alloc, key_json);
                    const empty = try mem_utils.dupe(self.alloc, "");
                    errdefer mem_utils.free(self.alloc, empty);
                    try detail.fields.append(self.alloc, .{ .key_json = key_json, .value_json = empty });
                    detail.text_field = detail.fields.items.len - 1;
                }
                try detail.text.appendSlice(self.alloc, encoded[1 .. encoded.len - 1]);
                continue;
            }
            const key_json_scratch = try std.json.Stringify.valueAlloc(event_alloc, key, .{});
            const value_json = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
            errdefer mem_utils.free(self.alloc, value_json);
            for (detail.fields.items) |*existing| {
                if (!std.mem.eql(u8, existing.key_json, key_json_scratch)) continue;
                mem_utils.free(self.alloc, existing.value_json);
                existing.value_json = value_json;
                break;
            } else {
                const key_json = try mem_utils.dupe(self.alloc, key_json_scratch);
                errdefer mem_utils.free(self.alloc, key_json);
                try detail.fields.append(self.alloc, .{ .key_json = key_json, .value_json = value_json });
            }
        }
    }

    fn count_reasoning(self: *Reducer, bytes: usize) Error!void {
        const limit = @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes);
        if (bytes > limit - self.reasoning_bytes) return error.ReplayTooLarge;
        self.reasoning_bytes += bytes;
    }

    /// Caller owns the bounded replay envelope; accumulators remain reducer-owned.
    fn reasoning_state(self: *const Reducer) (Error || std.Io.Writer.Error)!?[]u8 {
        if (self.reasoning[0].presence == .absent and self.reasoning[1].presence == .absent and self.reasoning_details.presence == .absent) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try out.writer.writeByte('{');
        for (reasoning_fields, self.reasoning) |key, part| {
            if (part.presence == .absent) continue;
            try std.json.Stringify.value(key, .{}, &out.writer);
            try out.writer.writeByte(':');
            try std.json.Stringify.value(if (part.presence == .value) part.bytes.items else @as(?[]const u8, null), .{}, &out.writer);
            try out.writer.writeByte(',');
        }
        const details = self.reasoning_details;
        if (details.presence != .absent) {
            try out.writer.writeAll("\"reasoning_details\":");
            if (details.presence == .null_value) {
                try out.writer.writeAll("null");
            } else {
                try out.writer.writeByte('[');
                for (details.items.items, 0..) |detail, index| {
                    if (index != 0) try out.writer.writeByte(',');
                    try detail.write(&out.writer);
                }
                try out.writer.writeByte(']');
            }
            try out.writer.writeByte(',');
        }
        try out.writer.writeAll("\"" ++ association_field ++ "\":[");
        for (self.tools.items, 0..) |tool, index| {
            if (index != 0) try out.writer.writeByte(',');
            try std.json.Stringify.value(tool.id.?, .{}, &out.writer);
        }
        try out.writer.writeAll("]}");
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
    }

    fn accept_identity(self: *Reducer, destination: *?[]u8, value: ?std.json.Value, max_bytes: usize) Error!void {
        const text = try string(value orelse return);
        if (text.len == 0) return error.InvalidChunk;
        if (text.len > max_bytes) return error.IdentityTooLarge;
        if (destination.*) |prior| {
            if (!std.mem.eql(u8, prior, text)) return error.ConflictingIdentity;
        } else destination.* = try mem_utils.dupe(self.alloc, text);
    }

    fn accept_tools(self: *Reducer, value: std.json.Value) Error!void {
        if (value != .array) return error.InvalidChunk;
        if (value.array.items.len > self.limits.tool_calls) return error.TooManyTools;
        if (value.array.items.len != 0 and self.choice == .none) return error.UnexpectedToolCall;
        for (value.array.items, 0..) |item, delta_index| {
            const delta = try object(item);
            const index = try index_value(delta.get("index") orelse return error.InvalidChunk);
            if (index >= self.limits.tool_calls) return error.TooManyTools;
            for (value.array.items[0..delta_index]) |prior| {
                if (try index_value((try object(prior)).get("index") orelse return error.InvalidChunk) == index) return error.ConflictingIdentity;
            }
            while (self.tools.items.len <= index) try self.tools.append(self.alloc, .{});
            const tool = &self.tools.items[index];
            if (non_null(delta, "type")) |kind| if (!std.mem.eql(u8, try string(kind), "function")) return error.InvalidChunk;
            try self.accept_identity(&tool.id, non_null(delta, "id"), self.limits.identity_bytes);
            if (tool.id) |id| for (self.tools.items, 0..) |other, other_index| {
                if (other_index != index and other.id != null and std.mem.eql(u8, id, other.id.?)) return error.ConflictingIdentity;
            };
            if (non_null(delta, "function")) |function_value| {
                const function = try object(function_value);
                if (non_null(function, "name")) |name_value| {
                    // Unadvertised names still reach the runtime, which pairs an
                    // unsupported-tool failure so the model can continue.
                    try append_bounded(self.alloc, &tool.name, try string(name_value), @min(max_name_bytes, self.limits.identity_bytes), error.IdentityTooLarge);
                    if (self.telemetry_evidence) |evidence| evidence.observeToken(try string(name_value));
                }
                if (non_null(function, "arguments")) |arguments| {
                    const text = try string(arguments);
                    try append_bounded(self.alloc, &tool.arguments, text, self.limits.arguments_bytes, error.ArgumentsTooLarge);
                    if (self.telemetry_evidence) |evidence| evidence.observeToken(text);
                }
            }
        }
    }

    /// Next streamed tool presentation event, borrowing reducer storage until
    /// the next mutation. A call starts on the first event that leaves it with
    /// an id and a well-formed name, so steering waits for the tool boundary
    /// instead of interrupting the model mid call; its arguments then follow
    /// as input deltas. Once they form a complete JSON object the start is
    /// reported again with them, so labels that depend on an argument (a
    /// skill resource) resolve before the provider finishes. Later chunks
    /// repeating the id or name never start it again, and the completed call
    /// stays authoritative for the name.
    fn next_tool_event(self: *Reducer) Error!?stream_provider.Event {
        for (self.tools.items) |*tool| {
            if (!tool.started) {
                const id = tool.id orelse continue;
                validate_name(tool.name.items) catch continue;
                tool.started = true;
                return .{ .tool_started = .{ .id = id, .name = tool.name.items } };
            }
            if (tool.arguments.items.len > tool.reported_arguments) {
                const start = tool.reported_arguments;
                tool.reported_arguments = tool.arguments.items.len;
                return .{ .tool_input_delta = tool.arguments.items[start..] };
            }
            if (!tool.reported_complete_arguments) {
                defer _ = self.event_arena.reset(.{ .retain_with_limit = 64 * 1024 });
                if (try tool_complete(self.event_arena.allocator(), tool.id, tool.name.items, tool.arguments.items)) {
                    tool.reported_complete_arguments = true;
                    return .{ .tool_started = .{ .id = tool.id.?, .name = tool.name.items, .arguments_json = tool.arguments.items } };
                }
            }
        }
        return null;
    }

    fn accept_usage(self: *Reducer, value: std.json.Value, final: bool) Error!void {
        const fields = try object(value);
        const input_details = non_null(fields, "prompt_tokens_details");
        const output_details = non_null(fields, "completion_tokens_details");
        const incoming = types.Usage{
            // Prompt tokens already include cache reads and writes, as in Responses.
            // DeepSeek and compatible gateways report cache hits at top-level
            // `prompt_cache_hit_tokens` when `prompt_tokens_details.cached_tokens`
            // is absent.
            .input_tokens = try token_count(fields, "prompt_tokens"),
            .output_tokens = try token_count(fields, "completion_tokens"),
            .cache_read_tokens = try nested_token_count(input_details, "cached_tokens") orelse
                try token_count(fields, "prompt_cache_hit_tokens"),
            .cache_write_tokens = try nested_token_count(input_details, "cache_write_tokens") orelse
                try nested_token_count(input_details, "cache_creation_input_tokens"),
            .reasoning_tokens = try nested_token_count(output_details, "reasoning_tokens"),
        };
        const incoming_total = try token_count(fields, "total_tokens");
        const usage = types.Usage{
            .input_tokens = incoming.input_tokens orelse self.usage.input_tokens,
            .output_tokens = incoming.output_tokens orelse self.usage.output_tokens,
            .cache_read_tokens = incoming.cache_read_tokens orelse self.usage.cache_read_tokens,
            .cache_write_tokens = incoming.cache_write_tokens orelse self.usage.cache_write_tokens,
            .reasoning_tokens = incoming.reasoning_tokens orelse self.usage.reasoning_tokens,
        };
        const total = incoming_total orelse self.usage_total;
        var final_fields = self.usage_final_fields;
        if (final) {
            final_fields.input = final_fields.input or incoming.input_tokens != null;
            final_fields.output = final_fields.output or incoming.output_tokens != null;
            final_fields.cache_read = final_fields.cache_read or incoming.cache_read_tokens != null;
            final_fields.cache_write = final_fields.cache_write or incoming.cache_write_tokens != null;
            final_fields.reasoning = final_fields.reasoning or incoming.reasoning_tokens != null;
            final_fields.total = final_fields.total or incoming_total != null;
        }
        // Carried progress values are lower bounds, not current or final assertions.
        if (total) |tokens| {
            const sum = std.math.add(u64, usage.input_tokens orelse 0, usage.output_tokens orelse 0) catch return error.InvalidChunk;
            const exact = (incoming.input_tokens != null and incoming.output_tokens != null) or (final_fields.input and final_fields.output);
            if (incoming_total != null or final_fields.total) {
                if (tokens < sum or (exact and tokens != sum)) return error.InvalidChunk;
            } else if (exact and sum < tokens) return error.InvalidChunk;
        }
        for (
            [_]?u64{ self.usage.input_tokens, self.usage.output_tokens, self.usage.cache_read_tokens, self.usage.cache_write_tokens, self.usage.reasoning_tokens, self.usage_total },
            [_]?u64{ usage.input_tokens, usage.output_tokens, usage.cache_read_tokens, usage.cache_write_tokens, usage.reasoning_tokens, total },
            [_]bool{ self.usage_final_fields.input, self.usage_final_fields.output, self.usage_final_fields.cache_read, self.usage_final_fields.cache_write, self.usage_final_fields.reasoning, self.usage_final_fields.total },
        ) |previous, current, was_final| {
            if (previous) |prior| {
                if (current.? < prior or (was_final and current.? != prior)) return error.ConflictingIdentity;
            }
        }
        self.usage = usage;
        self.usage_total = total;
        self.usage_final_fields = final_fields;
    }

    /// An in-stream error chunk is terminal: the response becomes a
    /// provider_error completion carrying a bounded, credential-masked detail.
    fn accept_error(self: *Reducer, value: std.json.Value) Error!void {
        var code: ?[]const u8 = null;
        var cause: ?types.ProviderFailureCause = null;
        var message: []const u8 = "Provider stream reported an error";
        switch (value) {
            .string => |text| message = text,
            .object => |fields| {
                if (non_null(fields, "message")) |text| if (text == .string) {
                    message = text.string;
                };
                for ([_][]const u8{ "code", "type", "status" }) |key| {
                    const text = scalar_text(non_null(fields, key)) orelse continue;
                    if (code == null) code = text;
                    if (cause == null) cause = stream_failure_cause(text);
                }
            },
            else => {},
        }
        self.failure_detail = try stream_failure_detail(self.alloc, code orelse "provider_error", message, self.credential);
        self.failure_cause = cause;
        self.phase = .done;
    }

    /// Interrupted and failed responses keep only calls whose identity, name,
    /// and arguments completed; truncated fragments are never materialized.
    fn drop_incomplete_tools(self: *Reducer) Error!void {
        var index: usize = 0;
        while (index < self.tools.items.len) {
            const tool = &self.tools.items[index];
            defer _ = self.event_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            if (try tool_complete(self.event_arena.allocator(), tool.id, tool.name.items, tool.arguments.items)) {
                index += 1;
                continue;
            }
            tool.deinit(self.alloc);
            _ = self.tools.orderedRemove(index);
        }
    }

    /// finish_reason (with or without [DONE]) is a normal terminal; EOF or
    /// [DONE] without one is an interruption (`finish_reason = null`), and an
    /// error chunk is `.provider_error`. Both keep accepted partial text and
    /// only completed calls. Length/filter/refusal remain explicit errors.
    /// Results use stream_provider.Result.deinit with this reducer's allocator.
    /// Observed tokens are not exact billing; no deferred lookup is invented.
    pub fn finish(self: *Reducer, cancelled: bool) Error!stream_provider.Result {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase == .closed) return error.StreamClosed;
        const failed = self.failure_detail != null;
        const reason: ?types.ProviderFinishReason = if (failed) .provider_error else self.finish_reason;
        const settled = !failed and reason != null;
        if (settled) {
            switch (reason.?) {
                .length => return error.OutputTruncated,
                .content_filter => return error.ContentFiltered,
                .stop, .tool_calls => {},
                else => return error.InvalidFinishReason,
            }
            if (self.refusal_seen) return error.Refused;
            if ((reason.? == .tool_calls) != (self.tools.items.len != 0)) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
            for (self.tools.items) |tool| {
                if (tool.id == null) return error.InvalidToolCallId;
                // A name outside the wire charset could never replay; that is a
                // broken stream, unlike an unadvertised but well-formed name.
                try validate_name(tool.name.items);
            }
        } else try self.drop_incomplete_tools();
        // Unsettled reasoning is not replayed: the retry starts a new response.
        const provider_state = if (!settled) null else self.reasoning_state() catch |err| switch (err) {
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
            }
            calls.deinit(self.alloc);
        }
        for (self.tools.items) |*tool| {
            // finish() is terminal: ownership moves to the result and the
            // emptied accumulators cost nothing at reducer deinit.
            const id = tool.id.?;
            tool.id = null;
            errdefer mem_utils.free(self.alloc, id);
            const name = try tool.name.toOwnedSlice(self.alloc);
            errdefer mem_utils.free(self.alloc, name);
            const classified = try classify_arguments(self.alloc, &tool.arguments);
            const arguments = try tool.arguments.toOwnedSlice(self.alloc);
            errdefer mem_utils.free(self.alloc, arguments);
            try calls.append(self.alloc, .{ .id = id, .name = name, .arguments_json = arguments, .argument_integrity = classified.integrity, .argument_diagnostic = classified.diagnostic });
        }
        const content = if (self.content.items.len != 0) try self.content.toOwnedSlice(self.alloc) else null;
        errdefer if (content) |text| mem_utils.free(self.alloc, text);
        const generation_id = self.generation_id;
        self.generation_id = null;
        errdefer if (generation_id) |id| mem_utils.free(self.alloc, id);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        const failure_detail = self.failure_detail;
        self.failure_detail = null;
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{
                .content = content,
                .tool_calls = owned_calls,
                .generation_id = generation_id,
                .finish_reason = reason,
                .usage = self.usage,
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

/// Error codes arrive as strings or numeric statuses; both classify alike.
fn scalar_text(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return switch (present) {
        .string => |text| text,
        .number_string => |text| text,
        else => null,
    };
}

fn tool_complete(alloc: Allocator, id: ?[]const u8, name: []const u8, arguments: []const u8) Error!bool {
    if (id == null) return false;
    validate_name(name) catch return false;
    check_json_depth(arguments) catch return false;
    return try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, arguments) == .valid;
}

fn integer(value: std.json.Value) Error!i64 {
    // Keep opaque metadata numbers lossless, but retain integer-only counters
    // and indexes with the same range as the ordinary JSON integer parser.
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

fn nested_token_count(value: ?std.json.Value, key: []const u8) Error!?u64 {
    const fields = value orelse return null;
    return token_count(try object(fields), key);
}

pub fn append_bounded(alloc: Allocator, destination: *std.ArrayList(u8), text: []const u8, limit: usize, failure: Error) Error!void {
    if (text.len > limit - destination.items.len) return failure;
    try destination.appendSlice(alloc, text);
}

/// Thin stream consumer, not a network transport. The source owns blocking-I/O
/// cancellation. EventSink receives synchronous presentation-only text. Stops
/// exactly at framed [DONE] or an error chunk, without waiting for EOF or
/// consuming another event; clean EOF settles whatever was accepted.
/// event_bytes also bounds all wire between dispatched data events (including
/// ignored fields/comments); total_wire_bytes bounds the entire consumed stream.
/// `credential` is masked out of in-stream error details.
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
            for (deltas.reasoning) |delta| if (delta) |text| evidence.observeToken(text);
        }
        if (events) |sink| {
            for (deltas.reasoning) |delta| if (delta) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .reasoning_delta = text });
            };
            if (deltas.content) |text| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(.{ .content_delta = text });
            }
            while (try reducer.next_tool_event()) |event| {
                if (cancel_flag.load(.seq_cst)) return error.Cancelled;
                try sink.emit(event);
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
        .properties = &.{.{ .name = "request", .json_type = .object, .shape = &.{ .object = &.{
            .properties = &.{.{ .name = "command", .json_type = .string }},
            .required = &.{"command"},
        } } }},
    } },
};

fn test_request() stream_provider.RequestData {
    return .{
        .model = "opaque/local-model:8b",
        .instructions = &.{ .{ .role = .system, .content = "first" }, .{ .role = .system, .content = "second" } },
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
}

fn test_tool_request() stream_provider.RequestData {
    var request = test_request();
    request.tools = .{ .advertised_names = &.{ "read_file", "shell" }, .advertised_functions = &test_functions };
    return request;
}

const test_stop = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}";
const test_tools_finish = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}";
const test_text = "{\"id\":\"chat-1\",\"model\":\"resolved-model\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\"},\"finish_reason\":null}]}";
const test_call = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"x\\\"}\"}}]}}]}";

fn test_accept(reducer: *Reducer, data: []const u8) Error!void {
    _ = try reducer.accept(data, false);
}

fn test_finish(reducer: *Reducer, terminal: []const u8) Error!stream_provider.Result {
    try test_accept(reducer, terminal);
    try test_accept(reducer, "[DONE]");
    return reducer.finish(false);
}

test "chat completions reasoning fields survive a completed response" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "reasoning", "reasoning_content" }) |field| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        for ([_][]const u8{ "think ", "carefully" }) |fragment| {
            const chunk = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"{s}\":\"{s}\"}}}}]}}", .{ field, fragment });
            defer alloc.free(chunk);
            try test_accept(&reducer, chunk);
        }
        try test_accept(&reducer, test_text);
        var result = try test_finish(&reducer, test_stop);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expect(result.completed.completion.provider_state_json != null);
        var state = try std.json.parseFromSlice(std.json.Value, alloc, result.completed.completion.provider_state_json.?, .{});
        defer state.deinit();
        try std.testing.expectEqualStrings("think carefully", state.value.object.get(field).?.string);
    }
}

test "chat completions reasoning deltas own decoded text and preserve null empty aliases" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":null,\"reasoning_content\":\"\",\"reasoning_details\":null}}]}");
    const chunk = try alloc.dupe(u8, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"think\\n\",\"reasoning_content\":\"other\\t\",\"content\":\"answer\"}}]}");
    defer alloc.free(chunk);
    const deltas = try reducer.accept(chunk, false);
    @memset(chunk, 'x');
    try std.testing.expectEqualStrings("think\n", deltas.reasoning[0].?);
    try std.testing.expectEqualStrings("other\t", deltas.reasoning[1].?);
    try std.testing.expectEqualStrings("answer", deltas.content.?);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":null,\"reasoning_content\":null}}]}");
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("{\"reasoning\":\"think\\n\",\"reasoning_content\":\"other\\t\",\"reasoning_details\":null,\"_tool_call_ids\":[]}", result.completed.completion.provider_state_json.?);
}

const test_reasoning = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"inspect\",\"reasoning_content\":\"carefully\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"first\",\"index\":0,\"signature\":\"signed\"}]}}]}";
const test_reasoning_continuation = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"second\",\"index\":0},{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\",\"extra\":{\"signature\":\"nested\",\"number\":0.12345678901234567890,\"large\":18446744073709551616}}]}}]}";

fn test_provider() model_provider.ProviderId {
    var provider = model_provider.parse("local").?;
    provider.configured.binding = @splat(1);
    return provider;
}

test "chat completions replay-only assistant supports silent-tool continuation and allocation failures" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const provider = test_provider();
            var first = try Reducer.init(alloc, test_request(), .{});
            defer first.deinit();
            try test_accept(&first, test_reasoning);
            var completion = try test_finish(&first, test_stop);
            defer completion.deinit(alloc);
            try std.testing.expect(completion.completed.completion.content == null);
            const replay: types.ProviderReplay = .{
                .source = .{ .provider = provider, .model = test_request().model },
                .parts_json = completion.completed.completion.provider_state_json.?,
            };
            var request = test_request();
            request.messages = &.{
                .{ .role = .assistant, .provider_replay = replay },
                .{ .role = .user, .content = "Summarize what you just did." },
            };
            const body = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(body);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
            defer parsed.deinit();
            const messages = parsed.value.object.get("messages").?.array.items;
            try std.testing.expectEqual(@as(usize, 3), messages.len);
            try std.testing.expect(messages[1].object.get("content").? == .null);
            try std.testing.expectEqualStrings("inspect", messages[1].object.get("reasoning").?.string);
            try std.testing.expect(messages[1].object.get("tool_calls") == null);
            try std.testing.expect(messages[1].object.get(association_field) == null);
            try std.testing.expectEqualStrings("Summarize what you just did.", messages[2].object.get("content").?.string);
            var continuation = try Reducer.init(alloc, request, .{});
            defer continuation.deinit();
            try test_accept(&continuation, test_text);
            var result = try test_finish(&continuation, test_stop);
            defer result.deinit(alloc);
            try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
            request.model = "another-model";
            const stripped = try build_request(alloc, request, .{ .provider = &provider });
            defer alloc.free(stripped);
            try std.testing.expect(std.mem.find(u8, stripped, "\"role\":\"assistant\"") == null);
            try std.testing.expect(request.messages[0].content == null);
            try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
        }
    };
    try Probe.run(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "chat completions stripped replay-only rows are omitted without changing canonical history" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var changed = provider;
    changed.configured.binding.?[0] ^= 1;
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = provider, .model = test_request().model },
        .parts_json = "{\"reasoning_details\":[{\"signature\":\"signed\"}],\"_tool_call_ids\":[]}",
    };
    for ([_]model_provider.ProviderSelection{
        .{ .provider = changed, .model = replay.source.model },
        .{ .provider = provider, .model = "another-model" },
    }) |target| for ([_]bool{ false, true }) |with_instructions| {
        var request = test_request();
        request.model = target.model;
        if (!with_instructions) request.instructions = &.{};
        request.messages = &.{
            .{ .role = .assistant, .provider_replay = replay },
            .{ .role = .assistant, .provider_replay = replay },
            .{ .role = .user, .content = "Summarize what you just did." },
        };
        const body = try build_request(alloc, request, .{ .provider = &target.provider });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const messages = parsed.value.object.get("messages").?.array.items;
        try std.testing.expectEqual(@as(usize, if (with_instructions) 2 else 1), messages.len);
        try std.testing.expectEqualStrings("user", messages[messages.len - 1].object.get("role").?.string);
        try std.testing.expectEqualStrings("Summarize what you just did.", messages[messages.len - 1].object.get("content").?.string);
        try std.testing.expect(std.mem.find(u8, body, "reasoning_details") == null);
        try std.testing.expectEqual(@as(usize, 3), request.messages.len);
        for (request.messages[0..2]) |message| {
            try std.testing.expect(message.content == null);
            try std.testing.expect(message.provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
            try std.testing.expect(message.provider_replay.?.matches(replay.source));
        }
    };
}

test "chat completions replay-only input rejects missing malformed over-limit or unpaired replay" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.messages = &.{.{ .role = .assistant }};
    try std.testing.expectError(error.InvalidProviderPrompt, build_request(alloc, request, .{ .provider = &provider }));
    try std.testing.expectError(error.InvalidProviderPrompt, Reducer.init(alloc, request, .{}));
    const oversized = try alloc.alloc(u8, types.ProviderReplay.max_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    for ([_]struct { raw: []const u8, failure: Error }{
        .{ .raw = "{", .failure = error.InvalidProviderState },
        .{ .raw = "{}", .failure = error.InvalidProviderState },
        .{ .raw = "{\"reasoning\":[],\"_tool_call_ids\":[]}", .failure = error.InvalidProviderState },
        .{ .raw = "{\"reasoning\":\"text\",\"_tool_call_ids\":[\"missing-call\"]}", .failure = error.InvalidProviderState },
        .{ .raw = "{\"reasoning\":\"text\",\"_tool_call_ids\":[],\"role\":\"system\"}", .failure = error.InvalidProviderState },
        .{ .raw = "{\"reasoning_details\":[" ++ "{\"nested\":" ** 64 ++ "0" ++ "}" ** 64 ++ "],\"_tool_call_ids\":[]}", .failure = error.JsonTooDeep },
        .{ .raw = oversized, .failure = error.ReplayTooLarge },
    }) |case| {
        request.messages = &.{.{ .role = .assistant, .provider_replay = .{
            .source = .{ .provider = provider, .model = request.model },
            .parts_json = case.raw,
        } }};
        try std.testing.expectError(case.failure, build_request(alloc, request, .{ .provider = &provider }));
    }
}

test "chat completions replay preserves sequence protected IDs affinity and canonical history" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_reasoning);
    try test_accept(&reducer, test_reasoning_continuation);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"functions/read:0\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = test_request().model }, .parts_json = completion.provider_state_json.? };
    var request = test_request();
    request.messages = &.{
        .{ .role = .assistant, .tool_calls = completion.tool_calls, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = completion.tool_calls[0].id, .content = "result" },
    };
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const assistant = messages[1].object;
    const details = assistant.get("reasoning_details").?.array.items;
    // Same-type, same-index streaming fragments replay as one block whose
    // later metadata survives; a different type stays its own entry.
    try std.testing.expectEqual(@as(usize, 2), details.len);
    try std.testing.expectEqualStrings("firstsecond", details[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("signed", details[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("nested", details[1].object.get("extra").?.object.get("signature").?.string);
    try std.testing.expectEqualStrings("functions/read:0", assistant.get("tool_calls").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("functions/read:0", messages[2].object.get("tool_call_id").?.string);
    try std.testing.expect(assistant.get(association_field) == null);
    try std.testing.expectEqualStrings("inspect", assistant.get("reasoning").?.string);
    try std.testing.expectEqualStrings("carefully", assistant.get("reasoning_content").?.string);
    try std.testing.expect(std.mem.find(u8, body, "\"number\":0.12345678901234567890,\"large\":18446744073709551616") != null);
    var changed = provider;
    changed.configured.binding.?[0] ^= 1;
    for ([_]model_provider.ProviderId{ changed, model_provider.parse("local").?, model_provider.ProviderId.named("remote") }) |other| {
        const stripped = try build_request(alloc, request, .{ .provider = &other });
        defer alloc.free(stripped);
        try std.testing.expect(std.mem.find(u8, stripped, "reasoning") == null);
        try std.testing.expect(std.mem.find(u8, stripped, "reirin_") != null);
    }
    request.model = "another-model";
    const stripped = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "reasoning") == null);
    try std.testing.expectEqualStrings("functions/read:0", completion.tool_calls[0].id);
    try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
}

test "chat completions projection keeps indivisible reasoning only with all associated calls" {
    const alloc = std.testing.allocator;
    const calls = [_]types.ToolCall{
        .{ .id = "vision:0", .name = "look", .arguments_json = "{}" },
        .{ .id = "read:1", .name = "read_file", .arguments_json = "{}" },
    };
    const replay: types.ProviderReplay = .{ .source = .{ .provider = test_provider(), .model = "model" }, .parts_json = "{\"reasoning_details\":[{\"signature\":\"opaque\"}],\"_tool_call_ids\":[\"vision:0\",\"read:1\"]}" };
    const retained = (try project_replay(alloc, replay, &calls, false, true)).?;
    try std.testing.expect(retained.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try project_replay(alloc, replay, calls[1..], true, true) == null);
    try std.testing.expect(try project_replay(alloc, replay, &.{}, true, true) == null);
    try std.testing.expect(try project_replay(alloc, replay, &calls, true, false) == null);
    try std.testing.expect(try project_replay(alloc, null, &calls, true, true) == null);
    const standalone: types.ProviderReplay = .{ .source = replay.source, .parts_json = "{\"reasoning\":\"thinking\",\"_tool_call_ids\":[]}" };
    try std.testing.expectEqualStrings(standalone.parts_json, (try project_replay(alloc, standalone, &.{}, false, true)).?.parts_json);
    var filtered = test_request();
    filtered.model = replay.source.model;
    filtered.messages = &.{
        .{ .role = .assistant, .tool_calls = calls[1..], .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = calls[1].id, .content = "result" },
    };
    try std.testing.expectError(error.InvalidProviderState, build_request(alloc, filtered, .{ .provider = &replay.source.provider }));
}

test "chat completions recovered replay rejects injection malformed associations and depth" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    for ([_][]const u8{
        "[]",                                                           "{",                                                                       "{}",                                                                  "{\"reasoning\":\"missing association\"}",
        "{\"reasoning\":[],\"_tool_call_ids\":[]}",                     "{\"reasoning_details\":[\"not an object\"],\"_tool_call_ids\":[]}",       "{\"reasoning_details\":{},\"_tool_call_ids\":[]}",                    "{\"reasoning\":null,\"_tool_call_ids\":[1]}",
        "{\"reasoning\":null,\"_tool_call_ids\":[\"x\",\"x\"]}",        "{\"reasoning\":null,\"_tool_call_ids\":[\"\"]}",                          "{\"reasoning\":\"one\",\"reasoning\":\"two\",\"_tool_call_ids\":[]}", "{\"reasoning\":null,\"_tool_call_ids\":[],\"role\":\"system\"}",
        "{\"reasoning\":null,\"_tool_call_ids\":[],\"tool_calls\":[]}", "{\"reasoning\":null,\"_tool_call_ids\":[],\"tool_choice\":\"required\"}",
    }) |raw| {
        var request = test_request();
        const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = request.model }, .parts_json = raw };
        request.messages = &.{.{ .role = .assistant, .content = "answer", .provider_replay = replay }};
        try std.testing.expectError(error.InvalidProviderState, build_request(alloc, request, .{ .provider = &provider }));
        try std.testing.expectError(error.InvalidProviderState, project_replay(alloc, replay, &.{}, true, true));
    }
    const deep = "{\"reasoning_details\":[" ++ "{\"nested\":" ** 64 ++ "0" ++ "}" ** 64 ++ "],\"_tool_call_ids\":[]}";
    try std.testing.expectError(error.JsonTooDeep, parse_replay(alloc, deep));
    const oversized = try alloc.alloc(u8, types.ProviderReplay.max_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ReplayTooLarge, parse_replay(alloc, oversized));
}

test "chat completions replay accepts exactly the byte and nesting limits" {
    const alloc = std.testing.allocator;
    const prefix = "{\"reasoning\":\"";
    const suffix = "\",\"_tool_call_ids\":[]}";
    const raw = try alloc.alloc(u8, types.ProviderReplay.max_bytes);
    defer alloc.free(raw);
    @memcpy(raw[0..prefix.len], prefix);
    @memset(raw[prefix.len .. raw.len - suffix.len], 'r');
    @memcpy(raw[raw.len - suffix.len ..], suffix);
    var parsed = try parse_replay(alloc, raw);
    defer parsed.deinit();
    try std.testing.expectEqual(raw.len - prefix.len - suffix.len, parsed.value.object.get("reasoning").?.string.len);
    const deepest = "{\"reasoning_details\":[" ++ "{\"nested\":" ** 62 ++ "0" ++ "}" ** 62 ++ "],\"_tool_call_ids\":[]}";
    var nested = try parse_replay(alloc, deepest);
    defer nested.deinit();
}

test "chat completions reasoning rejects malformed deltas and enforces aggregate and final bounds" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\"reasoning\":{}", "\"reasoning_content\":1", "\"reasoning_details\":{}", "\"reasoning_details\":[null]", "\"reasoning_details\":[[]]" }) |field| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const chunk = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{{s}}}}}]}}", .{field});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
    var baseline = try Reducer.init(alloc, test_request(), .{});
    defer baseline.deinit();
    try test_accept(&baseline, test_reasoning);
    var result = try test_finish(&baseline, test_stop);
    defer result.deinit(alloc);
    const size = result.completed.completion.provider_state_json.?.len;
    for ([_]usize{ size, size - 1 }) |limit| {
        var reducer = try Reducer.init(alloc, test_request(), .{ .reasoning_bytes = limit });
        defer reducer.deinit();
        try test_accept(&reducer, test_reasoning);
        if (limit == size) {
            var exact = try test_finish(&reducer, test_stop);
            defer exact.deinit(alloc);
        } else try std.testing.expectError(error.ReplayTooLarge, test_finish(&reducer, test_stop));
    }
    var bounded = try Reducer.init(alloc, test_request(), .{ .reasoning_bytes = size });
    defer bounded.deinit();
    // Merged fragments grow by their text only, so the streaming aggregate
    // bound trips after some repeats rather than on the second chunk.
    var accepted: usize = 0;
    while (bounded.accept(test_reasoning, false)) |_| {
        accepted += 1;
    } else |err| try std.testing.expectEqual(error.ReplayTooLarge, err);
    try std.testing.expect(accepted > 0 and accepted < size);
}

test "chat completions merges per-token reasoning_details fragments into one replay block" {
    const alloc = std.testing.allocator;
    // Keep the original per-token replay regression with a small injected cap:
    // unmerged metadata exceeds it, while two merged reasoning blocks fit.
    const fragment = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\" word\",\"format\":\"unknown\",\"index\":0}]}}]}";
    const fragments = 16;
    const reasoning_bytes = 384;
    var reducer = try Reducer.init(alloc, test_request(), .{ .reasoning_bytes = reasoning_bytes });
    defer reducer.deinit();
    for (0..fragments) |_| try test_accept(&reducer, fragment);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"signature\":\"final\",\"index\":0}]}}]}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"next\",\"format\":\"unknown\",\"index\":1}]}}]}");
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
    const state_json = result.completed.completion.provider_state_json.?;
    try std.testing.expect(state_json.len <= reasoning_bytes);
    var state = try std.json.parseFromSlice(std.json.Value, alloc, state_json, .{});
    defer state.deinit();
    const details = state.value.object.get("reasoning_details").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), details.len);
    const first = details[0].object;
    try std.testing.expectEqual(@as(usize, " word".len * fragments), first.get("text").?.string.len);
    try std.testing.expectEqualStrings(" word" ** fragments, first.get("text").?.string);
    try std.testing.expectEqualStrings("final", first.get("signature").?.string);
    try std.testing.expectEqualStrings("unknown", first.get("format").?.string);
    try std.testing.expectEqualStrings("next", details[1].object.get("text").?.string);
}

test "chat completions reasoning presentation checks cancellation before content from the same event" {
    const Observer = struct {
        flag: *std.atomic.Value(bool),
        cancel_on_reasoning: bool,
        reasoning_count: usize = 0,
        content_count: usize = 0,
        fn emit(raw: *anyopaque, event: stream_provider.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .reasoning_delta => |text| {
                    std.testing.expectEqualStrings("think\n", text) catch @panic("invalid reasoning presentation");
                    self.reasoning_count += 1;
                    if (self.cancel_on_reasoning) self.flag.store(true, .seq_cst);
                },
                .content_delta => self.content_count += 1,
                else => {},
            }
        }
    };
    const wire = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"think\\n\",\"content\":\"answer\"}}]}\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n";
    for ([_]bool{ false, true }) |cancel| {
        var flag = std.atomic.Value(bool).init(false);
        var observer: Observer = .{ .flag = &flag, .cancel_on_reasoning = cancel };
        var source = std.Io.Reader.fixed(wire);
        const sink: stream_provider.EventSink = .{ .context = &observer, .emit_fn = Observer.emit };
        if (cancel) {
            try std.testing.expectError(error.Cancelled, consume_stream(std.testing.allocator, &source, test_request(), .{}, sink, &flag, null));
        } else {
            var result = try consume_stream(std.testing.allocator, &source, test_request(), .{}, sink, &flag, null);
            defer result.deinit(std.testing.allocator);
        }
        try std.testing.expectEqual(@as(usize, 1), observer.reasoning_count);
        try std.testing.expectEqual(@as(usize, if (cancel) 0 else 1), observer.content_count);
    }
}

test "chat completions progress usage can finalize in a trailer but cannot decrease or contradict finals" {
    const alloc = std.testing.allocator;
    const progress = "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}";
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, progress);
    try test_accept(&reducer, progress);
    try test_accept(&reducer, test_stop);
    try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    for ([_]struct { usage: []const u8, failure: Error }{
        .{ .usage = "{\"prompt_tokens\":9,\"completion_tokens\":2,\"total_tokens\":11}", .failure = error.ConflictingIdentity },
        .{ .usage = "{\"prompt_tokens\":10,\"completion_tokens\":0,\"total_tokens\":10}", .failure = error.ConflictingIdentity },
        .{ .usage = "{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":11}", .failure = error.InvalidChunk },
        .{ .usage = "{\"prompt_tokens\":10,\"completion_tokens\":-1}", .failure = error.InvalidChunk },
        .{ .usage = "{\"prompt_tokens\":10,\"total_tokens\":9}", .failure = error.InvalidChunk },
    }) |case| for ([_]bool{ false, true }) |final| {
        var invalid = try Reducer.init(alloc, test_request(), .{});
        defer invalid.deinit();
        try test_accept(&invalid, progress);
        if (final) try test_accept(&invalid, test_stop);
        const chunk = try std.fmt.allocPrint(alloc, "{{\"choices\":{s},\"usage\":{s}}}", .{ if (final) "[]" else "[{\"index\":0,\"delta\":{}}]", case.usage });
        defer alloc.free(chunk);
        try std.testing.expectError(case.failure, invalid.accept(chunk, false));
    };
    var totals = try Reducer.init(alloc, test_request(), .{});
    defer totals.deinit();
    try test_accept(&totals, "{\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"total_tokens\":10}}");
    try test_accept(&totals, test_stop);
    try test_accept(&totals, "{\"choices\":[],\"usage\":{\"total_tokens\":11}}");
    try std.testing.expectError(error.ConflictingIdentity, totals.accept("{\"choices\":[],\"usage\":{\"total_tokens\":12}}", false));
}

fn test_usage_snapshot(reducer: *Reducer, usage: []const u8) Error!void {
    const choices = if (reducer.phase == .finished) "[]" else "[{\"index\":0,\"delta\":{}}]";
    const chunk = try std.fmt.allocPrint(reducer.alloc, "{{\"choices\":{s},\"usage\":{s}}}", .{ choices, usage });
    defer reducer.alloc.free(chunk);
    try test_accept(reducer, chunk);
}

test "chat completions final usage allows optional total metadata in either order" {
    const alloc = std.testing.allocator;
    const counts = "{\"prompt_tokens\":10,\"completion_tokens\":3}";
    const with_total = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}";
    for ([_]bool{ false, true }) |total_first| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const terminal = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{if (total_first) with_total else counts});
        defer alloc.free(terminal);
        try test_accept(&reducer, terminal);
        try test_usage_snapshot(&reducer, if (total_first) counts else with_total);
        try test_usage_snapshot(&reducer, "{}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":null,\"completion_tokens\":null,\"total_tokens\":null}");
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    }
}

test "chat completions usage reads cached prompt token details" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "cache_write_tokens", "cache_creation_input_tokens" }) |write_key| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const terminal = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":1000,\"completion_tokens\":10,\"prompt_tokens_details\":{{\"cached_tokens\":640,\"{s}\":100}}}}}}", .{write_key});
        defer alloc.free(terminal);
        try test_accept(&reducer, terminal);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        const usage = result.completed.completion.usage;
        try std.testing.expectEqual(@as(?u64, 1000), usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 640), usage.cache_read_tokens);
        try std.testing.expectEqual(@as(?u64, 100), usage.cache_write_tokens);
    }

    // DeepSeek-style top-level prompt_cache_hit_tokens and completion_tokens_details.reasoning_tokens.
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1200,\"completion_tokens\":300,\"total_tokens\":1500,\"prompt_cache_hit_tokens\":960,\"prompt_cache_miss_tokens\":240,\"completion_tokens_details\":{\"reasoning_tokens\":210}}}");
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        const usage = result.completed.completion.usage;
        try std.testing.expectEqual(@as(?u64, 1200), usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 300), usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 960), usage.cache_read_tokens);
        try std.testing.expectEqual(@as(?u64, 210), usage.reasoning_tokens);
    }
}

test "chat completions partial usage snapshots enrich without erasing known counters" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |final| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        if (final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, "{\"total_tokens\":13}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10}");
        try std.testing.expect(reducer.usage.output_tokens == null);
        try test_usage_snapshot(&reducer, "{\"completion_tokens\":3}");
        try test_usage_snapshot(&reducer, "{\"total_tokens\":null}");
        try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), reducer.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        if (!final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, "{}");
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 10), result.completed.completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), result.completed.completion.usage.output_tokens);
    }
    var progress = try Reducer.init(alloc, test_request(), .{});
    defer progress.deinit();
    try test_usage_snapshot(&progress, "{\"prompt_tokens\":10,\"completion_tokens\":1}");
    try test_usage_snapshot(&progress, "{\"completion_tokens\":2}");
    try test_accept(&progress, test_stop);
    try test_usage_snapshot(&progress, "{\"completion_tokens\":3,\"total_tokens\":13}");
    try std.testing.expectEqual(@as(?u64, 10), progress.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), progress.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 13), progress.usage_total);
}

test "chat completions partial final fields do not freeze carried progress observations" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"prompt_tokens\":10,\"total_tokens\":13}",
        "{}",
        "{\"prompt_tokens\":null,\"completion_tokens\":null,\"total_tokens\":null}",
    }) |initial_final| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
        try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, initial_final);
        try test_usage_snapshot(&reducer, "{\"completion_tokens\":3}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"total_tokens\":13}");
        try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 3), reducer.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try std.testing.expectError(error.ConflictingIdentity, test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}"));
    }
}

test "chat completions progress totals constrain current assertions rather than stale equality" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_usage_snapshot(&reducer, "{\"total_tokens\":13}");
        try test_usage_snapshot(&reducer, "{\"prompt_tokens\":14}");
        try std.testing.expectEqual(@as(?u64, 13), reducer.usage_total);
        try std.testing.expectEqual(@as(?u64, 14), reducer.usage.input_tokens);
    }
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}");
    try test_usage_snapshot(&reducer, "{\"completion_tokens\":2,\"total_tokens\":15}");
    try std.testing.expectEqual(@as(?u64, 10), reducer.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), reducer.usage.output_tokens);
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":13}");
    try test_accept(&reducer, test_stop);
    try test_usage_snapshot(&reducer, "{\"prompt_tokens\":13,\"completion_tokens\":2,\"total_tokens\":15}");
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 13), result.completed.completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), result.completed.completion.usage.output_tokens);
}

test "chat completions partial usage rejects conflicts against merged observations" {
    const alloc = std.testing.allocator;
    for ([_]struct { first: []const u8, next: []const u8, final: bool = false, failure: Error }{
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":3,\"total_tokens\":12}", .failure = error.InvalidChunk },
        .{ .first = "{\"total_tokens\":13}", .next = "{\"prompt_tokens\":10,\"completion_tokens\":2}", .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":14}", .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":3,\"total_tokens\":14}", .final = true, .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10,\"total_tokens\":13}", .next = "{\"completion_tokens\":2}", .final = true, .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13}", .next = "{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}", .final = true, .failure = error.ConflictingIdentity },
        .{ .first = "{\"prompt_tokens\":9223372036854775807}", .next = "{\"completion_tokens\":9223372036854775807,\"total_tokens\":9223372036854775807}", .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10,\"total_tokens\":13}", .next = "{\"completion_tokens\":4}", .final = true, .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"prompt_tokens\":9}", .failure = error.ConflictingIdentity },
        .{ .first = "{\"completion_tokens\":3}", .next = "{\"completion_tokens\":2}", .failure = error.ConflictingIdentity },
        .{ .first = "{\"total_tokens\":13}", .next = "{\"total_tokens\":12}", .failure = error.ConflictingIdentity },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"prompt_tokens\":11}", .final = true, .failure = error.ConflictingIdentity },
        .{ .first = "{\"completion_tokens\":3}", .next = "{\"completion_tokens\":4}", .final = true, .failure = error.ConflictingIdentity },
        .{ .first = "{\"total_tokens\":13}", .next = "{\"total_tokens\":14}", .final = true, .failure = error.ConflictingIdentity },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":-1}", .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"total_tokens\":-1}", .final = true, .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"completion_tokens\":1.5}", .final = true, .failure = error.InvalidChunk },
        .{ .first = "{\"prompt_tokens\":10}", .next = "{\"total_tokens\":\"13\"}", .failure = error.InvalidChunk },
    }) |case| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        if (case.final) try test_accept(&reducer, test_stop);
        try test_usage_snapshot(&reducer, case.first);
        const previous = reducer.usage;
        const previous_total = reducer.usage_total;
        const previous_final_fields = reducer.usage_final_fields;
        try std.testing.expectError(case.failure, test_usage_snapshot(&reducer, case.next));
        try std.testing.expectEqualDeep(previous, reducer.usage);
        try std.testing.expectEqual(previous_total, reducer.usage_total);
        try std.testing.expectEqualDeep(previous_final_fields, reducer.usage_final_fields);
        try std.testing.expectEqual(.closed, reducer.phase);
    }
}

test "chat completions opaque number preservation does not relax index or usage validation" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "-1", "0.0", "1e0", "9223372036854775808", "\"0\"", "null" }) |number| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        const chunk = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":{s},\"delta\":{{}}}}]}}", .{number});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
    }
    for ([_][]const u8{ "-1", "0.0", "1e0", "9223372036854775808", "\"0\"" }) |number| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        const chunk = try std.fmt.allocPrint(alloc, "{{\"choices\":[],\"usage\":{{\"completion_tokens\":{s}}}}}", .{number});
        defer alloc.free(chunk);
        try std.testing.expectError(error.InvalidChunk, reducer.accept(chunk, false));
    }
}

test "chat completions advertises no automatic tool controls without tools, but keeps an explicit none, in both modes" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const content = "<reirin_code>return 1;</reirin_code>";
    const text = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" ++ content ++ "\"}}]}";
    var request = test_request();
    request.provider_options.parallel_tool_calls = true;
    const auto_body = try build_request(alloc, request, .{ .tool_choice_mode = .send });
    defer alloc.free(auto_body);
    var auto_parsed = try std.json.parseFromSlice(std.json.Value, alloc, auto_body, .{});
    defer auto_parsed.deinit();
    for ([_][]const u8{ "tools", "tool_choice", "parallel_tool_calls" }) |field| try std.testing.expect(auto_parsed.value.object.get(field) == null);

    request.tool_choice = .none;
    for ([_]ToolChoiceMode{ .omit, .send }) |mode| {
        const body = try build_request(alloc, request, .{ .tool_choice_mode = mode });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        try std.testing.expect(fields.get("tools") == null and fields.get("parallel_tool_calls") == null);
        try std.testing.expectEqualStrings("none", fields.get("tool_choice").?.string);

        var source = std.Io.Reader.fixed("data: " ++ text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n");
        var result = try consume_stream(alloc, &source, request, .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings(content, result.completed.completion.content.?);
        try std.testing.expectEqual(@as(usize, 0), result.completed.completion.tool_calls.len);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
    }
}

test "chat completions exact text wire preserves instruction order and opaque model" {
    const alloc = std.testing.allocator;
    const body = try build_request(alloc, test_request(), .{});
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"model\":\"opaque/local-model:8b\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[{\"role\":\"system\",\"content\":\"first\\n\\nsecond\"},{\"role\":\"user\",\"content\":\"hi\"}]}", body);
}

test "chat completions merges leading system rows across both lanes only" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.instructions = &.{
        .{ .role = .system, .content = "first" },
        .{ .role = .system, .content = "" },
        .{ .role = .system, .content = "second" },
    };
    request.messages = &.{
        .{ .role = .system, .content = "" },
        .{ .role = .system, .content = "third" },
        .{ .role = .user, .content = "hi\nthere" },
        .{ .role = .assistant, .content = "answer" },
        .{ .role = .system, .content = "later" },
        .{ .role = .system, .content = "" },
        .{ .role = .user, .content = "follow-up" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const expected = [_]struct { role: []const u8, content: []const u8 }{
        .{ .role = "system", .content = "first\n\nsecond\n\nthird" },
        .{ .role = "user", .content = "hi\nthere" },
        .{ .role = "assistant", .content = "answer" },
        .{ .role = "system", .content = "later" },
        .{ .role = "system", .content = "" },
        .{ .role = "user", .content = "follow-up" },
    };
    try std.testing.expectEqual(expected.len, messages.len);
    for (expected, messages) |message, wire| {
        try std.testing.expectEqualStrings(message.role, wire.object.get("role").?.string);
        try std.testing.expectEqualStrings(message.content, wire.object.get("content").?.string);
    }
}

test "chat completions omits an empty leading system prefix" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.instructions = &.{.{ .role = .system, .content = "" }};
    request.messages = &.{ .{ .role = .system, .content = "" }, .{ .role = .user, .content = "hi" } };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]") != null);
}

test "chat completions sends only explicit sampling and token controls" {
    const alloc = std.testing.allocator;
    for ([_]Options{ .{}, .{ .temperature = 0.25 }, .{ .top_p = 0.5 }, .{ .max_tokens = 4096 } }) |options| {
        const body = try build_request(alloc, test_request(), options);
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        const temperature: ?f64 = if (fields.get("temperature")) |value| value.float else null;
        const top_p: ?f64 = if (fields.get("top_p")) |value| value.float else null;
        const max_tokens: ?u32 = if (fields.get("max_tokens")) |value| @intCast(value.integer) else null;
        try std.testing.expectEqual(options.temperature, temperature);
        try std.testing.expectEqual(options.top_p, top_p);
        try std.testing.expectEqual(options.max_tokens, max_tokens);
    }
}

test "chat completions nested builtin additional and dynamic tool wire" {
    const alloc = std.testing.allocator;
    var dynamic_schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}},\"required\":[\"query\"]}", .{});
    defer dynamic_schema.deinit();
    var request = test_tool_request();
    request.tools.additional_functions = &.{.{ .name = "permission_decision", .description = "Decide." }};
    request.tools.selected_dynamic = &.{.{ .name = "mcp_docs", .description = "Find docs.", .input_schema = dynamic_schema.value }};
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), tools.len);
    for (tools) |tool| {
        try std.testing.expectEqual(@as(u32, 2), tool.object.count());
        try std.testing.expectEqualStrings("function", tool.object.get("type").?.string);
        const function = tool.object.get("function").?.object;
        try std.testing.expectEqual(@as(u32, 3), function.count());
        try std.testing.expect(function.get("parameters").? == .object);
        try std.testing.expect(tool.object.get("inputSchema") == null);
    }
    const shell = tools[1].object.get("function").?.object;
    const nested = shell.get("parameters").?.object.get("properties").?.object.get("request").?.object;
    try std.testing.expectEqualStrings("command", nested.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("mcp_docs", tools[3].object.get("function").?.object.get("name").?.string);
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"mcp-1\",\"function\":{\"name\":\"mcp_docs\",\"arguments\":\"{\\\"query\\\":\\\"zig\\\"}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("mcp_docs", result.completed.completion.tool_calls[0].name);
}

test "chat completions bounds dynamic schema traversal before serialization" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"items\":" ** 65 ++ "{}" ++ "}" ** 65, .{});
    defer parsed.deinit();
    var request = test_request();
    request.tools.selected_dynamic = &.{.{ .name = "deep", .description = "Deep schema.", .input_schema = parsed.value }};
    try std.testing.expectError(error.JsonTooDeep, build_request(alloc, request, .{}));

    var exhausted_nodes = SchemaBudget{ .nodes = 0 };
    try std.testing.expectError(error.InvalidToolSchema, validate_dynamic_schema(.null, 0, &exhausted_nodes));
    var exhausted_strings = SchemaBudget{ .string_bytes = 2 };
    try std.testing.expectError(error.InvalidToolSchema, validate_dynamic_schema(.{ .string = "abc" }, 0, &exhausted_strings));
    var budget: SchemaBudget = .{};
    try std.testing.expectError(error.InvalidToolSchema, validate_dynamic_schema(.{ .float = std.math.inf(f64) }, 0, &budget));
}

test "chat completions history correlation preserves canonical IDs and JSON strings" {
    const alloc = std.testing.allocator;
    const call: types.ToolCall = .{ .id = "functions/read:0", .name = "read_file", .arguments_json = "{\"path\":\"a\\\"b\"}" };
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .assistant, .content = "reading", .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = call.id, .tool_name = call.name, .content = "result" },
        .{ .role = .user, .content = "continue" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const wire_call = messages[1].object.get("tool_calls").?.array.items[0].object;
    const wire_id = wire_call.get("id").?.string;
    try std.testing.expect(std.mem.startsWith(u8, wire_id, "reirin_"));
    try std.testing.expectEqualStrings(wire_id, messages[2].object.get("tool_call_id").?.string);
    try std.testing.expectEqualStrings(call.arguments_json, wire_call.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings("functions/read:0", call.id);
    try std.testing.expectEqualStrings(call.id, request.messages[1].tool_call_id.?);
}

test "chat completions tool choice controls and deliberate basic option mapping" {
    const alloc = std.testing.allocator;
    for ([_]types.ToolChoice{ .auto, .none, .required }) |choice| for ([_]ToolChoiceMode{ .omit, .send }) |mode| {
        var request = test_tool_request();
        request.tool_choice = choice;
        request.provider_options.parallel_tool_calls = false;
        const body = try build_request(alloc, request, .{ .tool_choice_mode = mode });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        try std.testing.expect(fields.get("tools") != null);
        try std.testing.expectEqual(choice == .none or mode == .send, fields.get("tool_choice") != null);
        if (choice == .none or mode == .send) try std.testing.expectEqualStrings(@tagName(choice), fields.get("tool_choice").?.string);
        try std.testing.expect(!fields.get("parallel_tool_calls").?.bool);
        try std.testing.expect(fields.get("max_tokens") == null and fields.get("max_completion_tokens") == null and fields.get("providerOptions") == null);
    };
    var request = test_request();
    request.tool_choice = .required;
    try std.testing.expectError(error.RequiredToolMissing, build_request(alloc, request, .{}));
    request = test_tool_request();
    request.tool_choice = .none;
    var none = try Reducer.init(alloc, request, .{});
    defer none.deinit();
    try std.testing.expectError(error.UnexpectedToolCall, none.accept(test_call, false));
    request.tool_choice = .required;
    var required = try Reducer.init(alloc, request, .{});
    defer required.deinit();
    try test_accept(&required, test_text);
    try std.testing.expectError(error.RequiredToolMissing, test_finish(&required, test_stop));
}

test "chat completions serializes retained tool images as one follow up user message and withholds them from denied results" {
    const alloc = std.testing.allocator;
    const images_a = [_]types.ToolImage{.{ .data = @constCast("aGVsbG8"), .mime_type = @constCast("image/png"), .machine = @constCast("host-only-machine-provenance") }};
    const images_b = [_]types.ToolImage{.{ .data = @constCast("d29ybGQ"), .mime_type = @constCast("image/jpeg") }};
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = null, .tool_calls = &.{
            .{ .id = "call-1", .name = "read_file", .arguments_json = "{}" },
            .{ .id = "call-2", .name = "read_file", .arguments_json = "{}" },
        } },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "image a", .tool_result_memory = .{ .tool_images = &images_a } },
        .{ .role = .tool, .tool_call_id = "call-2", .tool_name = "read_file", .content = "image b", .tool_result_memory = .{ .tool_images = &images_b } },
        .{ .role = .user, .content = "thanks" },
    };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    // merged system + user + assistant + tool + tool + merged follow-up + user
    try std.testing.expectEqual(@as(usize, 7), messages.len);
    try std.testing.expectEqualStrings("image a", messages[3].object.get("content").?.string);
    try std.testing.expectEqualStrings("tool", messages[4].object.get("role").?.string);
    const follow_up = messages[5].object;
    try std.testing.expectEqualStrings("user", follow_up.get("role").?.string);
    const parts = follow_up.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("Tool results returned 2 image(s).", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8", parts[1].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,d29ybGQ", parts[2].object.get("image_url").?.object.get("url").?.string);
    try std.testing.expectEqualStrings("thanks", messages[6].object.get("content").?.string);
    try std.testing.expect(std.mem.find(u8, body, "host-only-machine-provenance") == null);

    // A denied tool result never replays its images.
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = null, .tool_calls = &.{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }} },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"user_denied\"}}", .tool_result_status = .failure, .tool_result_memory = .{ .tool_images = &images_b } },
    };
    const denied = try build_request(alloc, request, .{});
    defer alloc.free(denied);
    try std.testing.expect(std.mem.find(u8, denied, "image_url") == null);
}

test "chat completions serializes user message images as content parts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(png_b64);
    const png = try alloc.alloc(u8, png_size);
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, png_b64);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pixel.png", .data = png });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const abs = try io_mod.dirRealpathAlloc(arena, tmp.dir, "pixel.png");
    const snapshot_dir = std.fs.path.dirname(abs).?;
    var attachment: types.ImageAttachment = .{
        .id = 1,
        .path = try arena.dupe(u8, abs),
        .media_type = try arena.dupe(u8, "image/png"),
    };
    try image_attachments.captureImageSnapshot(arena, &attachment, snapshot_dir);

    var request = test_request();
    request.messages = &.{.{ .role = .user, .content = "what is this", .images = &.{attachment} }};
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const user = messages[messages.len - 1].object;
    const parts = user.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("text", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("what is this", parts[0].object.get("text").?.string);
    const image_part = parts[1].object;
    try std.testing.expectEqualStrings("image_url", image_part.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, image_part.get("image_url").?.object.get("url").?.string, "data:image/png;base64,"));
}

test "chat completions JSON object output is opt in and does not alter prompts" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.instructions = &.{.{ .role = .system, .content = "Return JSON." }};
    request.messages = &.{.{ .role = .user, .content = "Judge this." }};
    for ([_]bool{ false, true }) |enabled| {
        request.json_object = enabled;
        const body = try build_request(alloc, request, .{});
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        if (enabled) {
            const format = root.get("response_format").?.object;
            try std.testing.expectEqual(@as(usize, 1), format.count());
            try std.testing.expectEqualStrings("json_object", format.get("type").?.string);
        } else try std.testing.expect(root.get("response_format") == null);
        const messages = root.get("messages").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), messages.len);
        try std.testing.expectEqualStrings("Return JSON.", messages[0].object.get("content").?.string);
        try std.testing.expectEqualStrings("Judge this.", messages[1].object.get("content").?.string);
    }
    const schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\"}", .{});
    defer schema.deinit();
    request.response_format = .{ .name = "answer", .description = "", .schema = schema.value };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
}

test "chat completions native computer historical screenshot remains a user image without machine provenance" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.messages = &.{.{
        .role = .user,
        .content = "Historical computer result: OK",
        .tool_result_memory = .{ .tool_images = &.{.{ .data = @constCast("aGVsbG8="), .mime_type = @constCast("image/png"), .machine = @constCast("private-machine") }} },
    }};
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64,aGVsbG8=") != null);
    try std.testing.expect(std.mem.find(u8, body, "private-machine") == null);
}

test "chat completions serializes verified images and structured response format" {
    const alloc = std.testing.allocator;
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"answer\":{\"type\":\"string\"}}}", .{});
    defer schema.deinit();
    var pixels = [_]u8{ 'h', 'e', 'l', 'l', 'o' };
    const verified = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    var request = test_request();
    request.messages = &.{.{ .role = .user, .content = "describe" }};
    request.tool_choice = .none;
    request.verified_images = &verified;
    request.response_format = .{ .name = "inspection", .description = "Image facts", .schema = schema.value };
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const parts = messages[messages.len - 1].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("describe", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("image_url", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8=", parts[1].object.get("image_url").?.object.get("url").?.string);
    const format = parsed.value.object.get("response_format").?.object;
    try std.testing.expectEqualStrings("json_schema", format.get("type").?.string);
    const json_schema = format.get("json_schema").?.object;
    try std.testing.expectEqualStrings("inspection", json_schema.get("name").?.string);
    try std.testing.expectEqualStrings("Image facts", json_schema.get("description").?.string);
    try std.testing.expect(json_schema.get("strict").?.bool);
    try std.testing.expectEqualStrings("object", json_schema.get("schema").?.object.get("type").?.string);
    try std.testing.expect(parsed.value.object.get("tools") == null);
}

test "chat completions sends named reasoning effort and omits the provider default" {
    const alloc = std.testing.allocator;
    var request = test_request();
    for ([_]?types.ReasoningEffort{ null, .auto, types.ReasoningEffort.literal("high") }) |effort| {
        request.provider_options.reasoning = effort;
        const body = try build_request(alloc, request, .{});
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const field = parsed.value.object.get("reasoning_effort");
        if (effort != null and !effort.?.isDefault()) {
            try std.testing.expectEqualStrings("high", field.?.string);
        } else try std.testing.expect(field == null);
    }
}

test "chat completions rejects unsupported requests and ambiguous selection" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.provider_options = .{ .fast = true };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{}));
    request = test_request();
    request.vision_mode = .optional;
    try std.testing.expectError(error.UnsupportedVision, build_request(alloc, request, .{}));
    request = test_request();
    request.response_format = .{ .name = "answer", .description = "", .schema = .null };
    try std.testing.expectError(error.InvalidStructuredResponseSchema, build_request(alloc, request, .{}));
    request = test_request();
    var pixels = [_]u8{ 1, 2, 3 };
    const verified = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    request.verified_images = &verified;
    request.messages = &.{ .{ .role = .user, .content = "one" }, .{ .role = .user, .content = "two" } };
    try std.testing.expectError(error.InvalidVerifiedImagePlacement, build_request(alloc, request, .{}));
    request = test_request();
    request.model = "";
    try std.testing.expectError(error.InvalidModel, build_request(alloc, request, .{}));
    request = test_request();
    request.instructions = &.{.{ .role = .user, .content = "untrusted" }};
    try std.testing.expectError(error.InvalidProviderPrompt, build_request(alloc, request, .{}));
    request = test_tool_request();
    request.tools.advertised_names = &.{"provider_native_search"};
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request.tools.advertised_names = &.{ "read_file", "read_file" };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request.tools.advertised_names = &.{"read_file"};
    request.tools.advertised_functions = &.{ test_functions[0], test_functions[0] };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
    request = test_request();
    request.tools.additional_functions = &.{ test_functions[0], test_functions[0] };
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{}));
}

test "chat completions rejects unmatched native malformed and duplicate history calls" {
    const alloc = std.testing.allocator;
    var request = test_request();
    var call: types.ToolCall = .{ .id = "call-1", .name = "read_file", .arguments_json = "{}" };
    var messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .tool_call_id = call.id, .content = "result" },
    };
    request.messages = &messages;
    messages[1].tool_call_id = "other";
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
    messages[1].tool_call_id = call.id;
    call.provenance = .provider_executed;
    messages[0].tool_calls = &.{call};
    try std.testing.expectError(error.UnsupportedToolProvenance, build_request(alloc, request, .{}));
    call.provenance = .reirin_local;
    call.arguments_json = "[]";
    messages[0].tool_calls = &.{call};
    try std.testing.expectError(error.InvalidToolArguments, build_request(alloc, request, .{}));
    call.arguments_json = "{}";
    messages[0].tool_calls = &.{ call, call };
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
    messages[0].tool_calls = &.{call};
    messages[0].provider_replay = .{ .source = .{ .provider = model_provider.ProviderId.named("remote"), .model = "old" }, .parts_json = "[]" };
    try std.testing.expectError(error.UnsupportedReplay, build_request(alloc, request, .{}));
}

test "chat completions replays malformed-argument recovery and permission feedback" {
    const alloc = std.testing.allocator;
    var request = test_request();
    // The runtime keeps a malformed call as "{}" beside its diagnosed error so
    // the model can reissue it; the recovery request must still serialize.
    const call: types.ToolCall = .{ .id = "call-1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json };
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
    const feedback = wire[wire.len - 1].object;
    try std.testing.expectEqualStrings("user", feedback.get("role").?.string);
    try std.testing.expectEqualStrings("feedback marker", feedback.get("content").?.string);
    try std.testing.expect(feedback.get("tool_call_id") == null);
    try std.testing.expectEqualStrings("{}", wire[wire.len - 3].object.get("tool_calls").?.array.items[0].object.get("function").?.object.get("arguments").?.string);

    // Only permission feedback may carry a source call id outside a tool result.
    var spoofed = messages;
    spoofed[3].permission_feedback = false;
    request.messages = &spoofed;
    try std.testing.expectError(error.InvalidToolHistory, build_request(alloc, request, .{}));
}

test "chat completions terminal usage cannot introduce content tools or a different finish" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { delta: []const u8, reason: []const u8 }{
        .{ .delta = "{\"content\":\"late\"}", .reason = "stop" },
        .{ .delta = "{\"tool_calls\":[{}]}", .reason = "stop" },
        .{ .delta = "{\"refusal\":\"blocked\"}", .reason = "stop" },
        .{ .delta = "{\"reasoning\":\"late\"}", .reason = "stop" },
        .{ .delta = "{\"role\":\"user\"}", .reason = "stop" },
        .{ .delta = "{}", .reason = "tool_calls" },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        const trailer = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{s},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}}}", .{ case.delta, case.reason });
        defer alloc.free(trailer);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(trailer, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_stop);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}");
    // A finish_reason is terminal evidence even when [DONE] never arrives.
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
}

test "chat completions accepts a repeated usage-less finish before a usage-only chunk" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    // Mirrors a captured Chat Completions stream tail. Its documented
    // chunk schema has nullable delta content/role/tool_calls, a nullable
    // top-level reasoning_summary, and with stream_options.include_usage a
    // final chunk whose choices are empty and usage is populated.
    const wire =
        "data: {\"id\": \"chatcmpl-1\", \"object\": \"chat.completion.chunk\", \"created\": 1792453900, \"model\": \"fixture-model\", \"choices\": [{\"index\": 0, \"delta\": {\"content\": \"How can I help\", \"role\": \"assistant\", \"tool_calls\": null}, \"finish_reason\": null}], \"reasoning_summary\": null}\n\n" ++
        "data: {\"id\": \"chatcmpl-1\", \"object\": \"chat.completion.chunk\", \"created\": 1792453900, \"model\": \"fixture-model\", \"choices\": [{\"index\": 0, \"delta\": {\"content\": \" you with?\", \"role\": \"assistant\", \"tool_calls\": null}, \"finish_reason\": \"stop\"}], \"reasoning_summary\": null}\n\n" ++
        "data: {\"id\": \"chatcmpl-1\", \"object\": \"chat.completion.chunk\", \"created\": 1792453900, \"model\": \"fixture-model\", \"choices\": [{\"index\": 0, \"delta\": {}, \"finish_reason\": \"stop\"}]}\n\n" ++
        "data: {\"id\": \"chatcmpl-1\", \"object\": \"chat.completion.chunk\", \"created\": 1792453900, \"model\": \"fixture-model\", \"choices\": [], \"usage\": {\"prompt_tokens\": 8643, \"completion_tokens\": 27, \"total_tokens\": 8670, \"prompt_tokens_details\": {\"cached_tokens\": 0}, \"completion_tokens_details\": {\"reasoning_tokens\": 3}}, \"server_timing\": {\"server_latency_ms\": 585.42}}\n\n" ++
        "data: [DONE]\n\n";
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqualStrings("How can I help you with?", completion.content.?);
    try std.testing.expectEqual(@as(?u64, 8643), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 27), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 0), completion.usage.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 3), completion.usage.reasoning_tokens);
}

test "chat completions repeated usage-less finish keeps terminal strictness" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_tools| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, if (with_tools) test_call else test_text);
        const finish = if (with_tools) test_tools_finish else test_stop;
        try test_accept(&reducer, finish);
        try std.testing.expect((try reducer.accept(finish, false)).content == null);
        try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}");
        // Usage is recorded once: a later conflicting usage-only chunk fails.
        try std.testing.expectError(error.ConflictingIdentity, reducer.accept("{\"choices\":[],\"usage\":{\"prompt_tokens\":17,\"completion_tokens\":6,\"total_tokens\":23}}", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_call);
        try test_accept(&reducer, test_tools_finish);
        try test_accept(&reducer, test_tools_finish);
        try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22}}");
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), result.completed.completion.tool_calls.len);
        try std.testing.expectEqual(@as(?u64, 16), result.completed.completion.usage.input_tokens);
    }
    {
        // No usage anywhere keeps today's terminal settlement.
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
        try std.testing.expect(result.completed.completion.usage.input_tokens == null);
    }
    {
        // A repeat may spell out the documented nullable delta fields.
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_call);
        try test_accept(&reducer, test_tools_finish);
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":null,\"role\":null,\"tool_calls\":null},\"finish_reason\":\"tool_calls\"}],\"reasoning_summary\":null}");
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\",\"role\":\"assistant\",\"tool_calls\":null},\"finish_reason\":\"tool_calls\"}]}");
        try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":16,\"completion_tokens\":6,\"total_tokens\":22},\"server_timing\":{\"server_latency_ms\":1.5}}");
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, result.completed.completion.finish_reason.?);
        try std.testing.expectEqual(@as(usize, 1), result.completed.completion.tool_calls.len);
        try std.testing.expectEqual(@as(?u64, 6), result.completed.completion.usage.output_tokens);
    }
    const rejected = [_][]const u8{
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{}]},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[]},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"late\"},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\" more\"},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"blocked\"},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"user\"},\"finish_reason\":\"stop\"}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}",
    };
    for (rejected) |chunk| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(chunk, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions repeated terminal choices reject invalid or conflicting usage" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { usage: []const u8, seed_usage: bool = false, expected: Error = error.InvalidChunk }{
        .{ .usage = "{\"prompt_tokens\":-1}" },
        .{ .usage = "{\"prompt_tokens\":1.5}" },
        .{ .usage = "{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":3}" },
        .{ .usage = "{\"prompt_tokens\":2,\"completion_tokens\":1,\"total_tokens\":3}", .seed_usage = true, .expected = error.ConflictingIdentity },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        if (case.seed_usage) try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}");
        const trailer = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{s}}}", .{case.usage});
        defer alloc.free(trailer);
        try std.testing.expectError(case.expected, reducer.accept(trailer, false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions owns fragmented interleaved tools and results independently" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    var result: stream_provider.Result = undefined;
    {
        defer reducer.deinit();
        const fragment = try alloc.dupe(u8, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call-2\",\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"request\\\":\"}},{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":\"read_\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}");
        defer alloc.free(fragment);
        try test_accept(&reducer, fragment);
        @memset(fragment, 'x');
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\",\"arguments\":\"\\\"a\\\"}\"}},{\"index\":1,\"function\":{\"name\":\"ell\",\"arguments\":\"{\\\"command\\\":\\\"pwd\\\"}}\"}}]}}]}");
        result = try test_finish(&reducer, test_tools_finish);
    }
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call-1", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("{\"request\":{\"command\":\"pwd\"}}", completion.tool_calls[1].arguments_json);
    try std.testing.expectEqual(types.ToolExecutionProvenance.reirin_local, completion.tool_calls[1].provenance);
    try std.testing.expect(completion.billing == null);
    try std.testing.expectEqual(stream_provider.UsageUnavailable.possibly_billed, result.completed.usage.unavailable);
}

test "chat completions classifies malformed duplicate-key and nonobject arguments for runtime recovery" {
    const alloc = std.testing.allocator;
    const Case = struct { arguments: []const u8, integrity: types.ToolArgumentIntegrity, failure: ?types.ToolArgumentDiagnostic.Failure };
    for ([_]Case{
        .{ .arguments = "", .integrity = .malformed_json, .failure = .truncated },
        .{ .arguments = "{", .integrity = .malformed_json, .failure = .truncated },
        .{ .arguments = "{}junk", .integrity = .malformed_json, .failure = .syntax_error },
        .{ .arguments = "{\"x\":1,\"x\":2}", .integrity = .malformed_json, .failure = .rejected_value },
        .{ .arguments = "[]", .integrity = .non_object_json, .failure = null },
        .{ .arguments = "null", .integrity = .non_object_json, .failure = null },
        .{ .arguments = "3", .integrity = .non_object_json, .failure = null },
    }) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":\"read_file\",\"arguments\":");
        try std.json.Stringify.value(case.arguments, .{}, &out.writer);
        try out.writer.writeAll("}}]}}]}");
        try test_accept(&reducer, out.written());
        var result = try test_finish(&reducer, test_tools_finish);
        defer result.deinit(alloc);
        const calls = result.completed.completion.tool_calls;
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("call-1", calls[0].id);
        try std.testing.expectEqualStrings("read_file", calls[0].name);
        try std.testing.expectEqualStrings("{}", calls[0].arguments_json);
        try std.testing.expectEqual(case.integrity, calls[0].argument_integrity);
        if (case.failure) |failure| {
            try std.testing.expectEqual(failure, calls[0].argument_diagnostic.?.failure);
            try std.testing.expectEqual(case.arguments.len, calls[0].argument_diagnostic.?.input_bytes);
        } else try std.testing.expect(calls[0].argument_diagnostic == null);
        try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, result.completed.completion.finish_reason);
    }
}

test "chat completions emits unadvertised tool names for runtime rejection" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-9\",\"function\":{\"name\":\"not_advertised\",\"arguments\":\"{\\\"a\\\":1}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const calls = result.completed.completion.tool_calls;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("not_advertised", calls[0].name);
    try std.testing.expectEqualStrings("{\"a\":1}", calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, calls[0].argument_integrity);
}

test "chat completions terminal evidence and finish reasons are strict" {
    const alloc = std.testing.allocator;
    {
        // [DONE] without a finish_reason is an interruption, not success.
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try test_accept(&reducer, "[DONE]");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expect(result.completed.completion.finish_reason == null);
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expectEqual(types.ProviderCompletionDisposition.interrupted, types.classifyProviderCompletion(result.completed.completion));
    }
    for ([_]struct { reason: []const u8, failure: Error }{
        .{ .reason = "length", .failure = error.OutputTruncated },
        .{ .reason = "content_filter", .failure = error.ContentFiltered },
        .{ .reason = "stop", .failure = error.InconsistentFinishReason },
    }) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_call);
        const terminal = try std.fmt.allocPrint(alloc, "{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}", .{case.reason});
        defer alloc.free(terminal);
        try std.testing.expectError(case.failure, test_finish(&reducer, terminal));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"No.\"},\"finish_reason\":\"stop\"}]}");
        try test_accept(&reducer, "[DONE]");
        try std.testing.expectError(error.Refused, reducer.finish(false));
    }
    {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        try std.testing.expectError(error.InconsistentFinishReason, test_finish(&reducer, test_tools_finish));
    }
}

test "chat completions error chunks settle as redacted provider failures" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const partial_call = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call-2\",\"function\":{\"name\":\"shell\",\"arguments\":\"{\\\"re\"}}]}}]}";
    const cases = [_]struct { chunk: []const u8, cause: ?types.ProviderFailureCause, detail: []const u8 }{
        .{ .chunk = "{\"error\":{\"message\":\"slow down\",\"code\":\"rate_limit_exceeded\"}}", .cause = .rate_limited, .detail = "rate_limit_exceeded: slow down" },
        .{ .chunk = "{\"error\":{\"message\":\"busy\",\"type\":\"overloaded_error\"}}", .cause = null, .detail = "overloaded_error: busy" },
        .{ .chunk = "{\"error\":{\"message\":\"key sk-live rejected\",\"code\":401}}", .cause = .non_retryable, .detail = "401: key ******* rejected" },
        .{ .chunk = "{\"error\":{\"message\":\"bad\",\"type\":\"invalid_request_error\"}}", .cause = .non_retryable, .detail = "invalid_request_error: bad" },
        .{ .chunk = "{\"error\":\"upstream reset\"}", .cause = null, .detail = "provider_error: upstream reset" },
        .{ .chunk = "{\"error\":{\"message\":\"provider_error\",\"code\":\"provider_error\"}}", .cause = null, .detail = "provider_error" },
        .{ .chunk = "{\"error\":{\"message\":\"overloaded_error\",\"type\":\"overloaded_error\"}}", .cause = null, .detail = "overloaded_error" },
        .{ .chunk = "{\"error\":{\"message\":\"sk-live\",\"code\":\"sk-live\"}}", .cause = null, .detail = "*******" },
    };
    for (cases) |case| {
        // Partial text and a completed call survive; a truncated call does not.
        const wire = try std.mem.concat(alloc, u8, &.{ "data: ", test_text, "\n\ndata: ", test_call, "\n\ndata: ", partial_call, "\n\ndata: ", case.chunk, "\n\ndata: never read\n\n" });
        defer alloc.free(wire);
        var source = std.Io.Reader.fixed(wire);
        var result = try consume_stream(alloc, &source, test_tool_request(), .{}, null, &cancelled, "sk-live");
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
        try std.testing.expectEqualStrings(case.detail, completion.provider_failure_detail.?);
        try std.testing.expectEqualStrings("hello", completion.content.?);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings("call-1", completion.tool_calls[0].id);
        try std.testing.expect(completion.provider_state_json == null);
        try std.testing.expectEqual(types.ProviderCompletionDisposition.provider_failure, types.classifyProviderCompletion(completion));
    }
}

test "chat completions failed and interrupted streams retain only observed usage" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const progress = "data: {\"choices\":[{\"index\":0,\"delta\":{}}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}\n\n";
    for ([_]bool{ false, true }) |with_usage| {
        for ([_][]const u8{ "data: {\"error\":{\"code\":\"provider_error\",\"message\":\"unavailable\"}}\n\n", "data: [DONE]\n\n", "" }) |terminal| {
            const wire = try std.mem.concat(alloc, u8, &.{ if (with_usage) progress else "", terminal });
            defer alloc.free(wire);
            var source = std.Io.Reader.fixed(wire);
            var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
            defer result.deinit(alloc);
            try std.testing.expectEqual(@as(?u64, if (with_usage) 1 else null), result.completed.completion.usage.input_tokens);
            try std.testing.expectEqual(@as(?u64, if (with_usage) 1 else null), result.completed.completion.usage.output_tokens);
            try std.testing.expect(result.completed.completion.billing == null);
            try std.testing.expectEqual(stream_provider.UsageUnavailable.possibly_billed, result.completed.usage.unavailable);
        }
    }
}

test "chat completions interrupted streams keep partial text and only completed calls" {
    const alloc = std.testing.allocator;
    const cancelled = std.atomic.Value(bool).init(false);
    const partial_call = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call-2\",\"function\":{\"name\":\"shell\",\"arguments\":\"{\\\"re\"}}]}}]}";
    for ([_][]const u8{ "", "data: [DONE]\n\n", "data: " ++ test_text, "data: " ++ test_text ++ "\n", "data: {" }) |ending| {
        const wire = try std.mem.concat(alloc, u8, &.{ "data: ", test_text, "\n\ndata: ", test_call, "\n\ndata: ", partial_call, "\n\n", ending });
        defer alloc.free(wire);
        var source = std.Io.Reader.fixed(wire);
        var result = try consume_stream(alloc, &source, test_tool_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expect(completion.finish_reason == null);
        try std.testing.expectEqualStrings("hello", completion.content.?);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings("{\"path\":\"x\"}", completion.tool_calls[0].arguments_json);
        try std.testing.expect(completion.provider_failure_detail == null);
        try std.testing.expectEqual(types.ProviderCompletionDisposition.interrupted, types.classifyProviderCompletion(completion));
    }
    // Cancellation still wins over an interrupted settlement.
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    try std.testing.expectError(error.Cancelled, reducer.finish(true));
}

test "chat completions rejects malformed chunks contradictory identities and extra choices" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { first: ?[]const u8 = null, chunk: []const u8, failure: Error }{
        .{ .chunk = "not JSON", .failure = error.InvalidChunk },
        .{ .chunk = "{", .failure = error.InvalidChunk },
        .{ .chunk = "null", .failure = error.InvalidChunk },
        .{ .chunk = "[]", .failure = error.InvalidChunk },
        .{ .chunk = "{\"type\":\"future.event\"}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[],\"choices\":[]}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[{\"index\":1,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{}},{\"index\":1,\"delta\":{}}]}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"unknown\"}]}", .failure = error.InvalidFinishReason },
        .{ .first = test_stop, .chunk = test_tools_finish, .failure = error.InconsistentFinishReason },
        .{ .first = test_stop, .chunk = "{\"choices\":[{\"index\":0,\"delta\":{}}]}", .failure = error.InconsistentFinishReason },
        .{ .first = test_text, .chunk = "{\"id\":\"other\",\"choices\":[]}", .failure = error.ConflictingIdentity },
        .{ .first = test_text, .chunk = "{\"model\":\"\",\"choices\":[]}", .failure = error.InvalidChunk },
        .{ .first = test_call, .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"other\"}]}}]}", .failure = error.ConflictingIdentity },
        .{ .first = test_call, .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call-1\"}]}}]}", .failure = error.ConflictingIdentity },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":-1}]}}]}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0},{\"index\":0}]}}]}", .failure = error.ConflictingIdentity },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"web_search\"}]}}]}", .failure = error.InvalidChunk },
        .{ .chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":{}}}]}", .failure = error.InvalidChunk },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        if (case.first) |first| try test_accept(&reducer, first);
        try std.testing.expectError(case.failure, reducer.accept(case.chunk, false));
        try std.testing.expectError(error.StreamClosed, reducer.accept(test_stop, false));
    }
}

test "chat completions accepts a model label that changes mid-stream" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"id\":\"chat-1\",\"model\":\"z-ai/glm-5.3-flash\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hel\"},\"finish_reason\":null}]}");
    try test_accept(&reducer, "{\"id\":\"chat-1\",\"model\":\"zai-org/glm-5.3-flash\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo\"},\"finish_reason\":null}]}");
    try test_accept(&reducer, test_stop);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
    try std.testing.expectEqualStrings("chat-1", result.completed.completion.generation_id.?);
}

test "chat completions usage trailers preserve observations without billing" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    try test_accept(&reducer, test_stop);
    const usage = "{\"choices\":[],\"usage\":{\"prompt_tokens\":17,\"completion_tokens\":3,\"total_tokens\":20}}";
    try test_accept(&reducer, usage);
    try test_accept(&reducer, usage);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expectEqualStrings("chat-1", completion.generation_id.?);
    try std.testing.expectEqual(@as(?u64, 17), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), completion.usage.output_tokens);
    try std.testing.expect(completion.billing == null);
    try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    for ([_][]const u8{
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":-1}}",
        "{\"choices\":[],\"usage\":{\"completion_tokens\":1.5}}",
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":3,\"total_tokens\":8}}",
    }) |invalid| {
        var bad = try Reducer.init(alloc, test_request(), .{});
        defer bad.deinit();
        try test_accept(&bad, test_stop);
        try std.testing.expectError(error.InvalidChunk, bad.accept(invalid, false));
    }
}

test "chat completions stream framing handles chunks trailers truncation and wire caps" {
    const alloc = std.testing.allocator;
    const wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n";
    const cancelled = std.atomic.Value(bool).init(false);
    for ([_]usize{ 1, 2, 7, 31, 1024 }) |size| {
        const buffer = try alloc.alloc(u8, size);
        defer alloc.free(buffer);
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer);
        var result = try consume_stream(alloc, &source.interface, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
        try std.testing.expectEqual(@as(?u64, 5), result.completed.completion.usage.input_tokens);
    }
    for ([_][]const u8{ "", "data: [DONE]\n\n", "data: " ++ test_text ++ "\n\n", "data: " ++ test_text ++ "\n\ndata: [DONE]" }) |truncated| {
        var source = std.Io.Reader.fixed(truncated);
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expect(result.completed.completion.finish_reason == null);
    }
    for ([_][]const u8{ "data: " ++ test_stop ++ "\n\n", "data: " ++ test_stop ++ "\n\ndata: [DONE]", "data: " ++ test_stop ++ "\n\ndata: [DONE]\n" }) |unterminated| {
        var source = std.Io.Reader.fixed(unterminated);
        var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completed.completion.finish_reason.?);
    }
    {
        var source = std.Io.Reader.fixed(": comment\n" ** 20);
        try std.testing.expectError(error.EventTooLarge, consume_stream(alloc, &source, test_request(), .{ .event_bytes = 30 }, null, &cancelled, null));
    }
    {
        var source = std.Io.Reader.fixed(": comment\n\n" ** 20);
        try std.testing.expectError(error.StreamTooLarge, consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = 30 }, null, &cancelled, null));
    }
    {
        var source = std.Io.Reader.fixed(wire);
        try std.testing.expectError(error.StreamTooLarge, consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = wire.len - 1 }, null, &cancelled, null));
    }
    // A terminal delimiter is sufficient: never wait for a failing next read.
    var source = std.Io.Reader.failing;
    source.buffer = @constCast(wire);
    source.end = wire.len;
    var result = try consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null);
    defer result.deinit(alloc);
}

test "chat completions reducer caps events content identities arguments tools and nesting" {
    const alloc = std.testing.allocator;
    for ([_]struct { limits: Limits, chunk: []const u8, failure: Error }{
        .{ .limits = .{ .event_bytes = 1 }, .chunk = test_text, .failure = error.EventTooLarge },
        .{ .limits = .{ .total_wire_bytes = 1 }, .chunk = test_text, .failure = error.StreamTooLarge },
        .{ .limits = .{ .events = 0 }, .chunk = test_text, .failure = error.TooManyEvents },
        .{ .limits = .{ .identity_bytes = 2 }, .chunk = test_text, .failure = error.IdentityTooLarge },
        .{ .limits = .{ .content_bytes = 4 }, .chunk = test_text, .failure = error.ContentTooLarge },
        .{ .limits = .{ .arguments_bytes = 2 }, .chunk = test_call, .failure = error.ArgumentsTooLarge },
        .{ .limits = .{ .tool_calls = 0 }, .chunk = test_call, .failure = error.TooManyTools },
        .{ .limits = .{}, .chunk = "[" ** 65 ++ "]" ** 65, .failure = error.JsonTooDeep },
    }) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), case.limits);
        defer reducer.deinit();
        try std.testing.expectError(case.failure, reducer.accept(case.chunk, false));
    }
    var reducer = try Reducer.init(alloc, test_request(), .{ .content_bytes = 5, .events = 3 });
    defer reducer.deinit();
    try test_accept(&reducer, test_text);
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
}

test "chat completions cancellation poisons retained state and progress cannot execute tools" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_call);
    try std.testing.expectError(error.Cancelled, reducer.accept(test_tools_finish, true));
    try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    var cancelled = std.atomic.Value(bool).init(true);
    var source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\n");
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null));
    var request = test_request();
    request.budget = .{ .cancel_flag = &cancelled };
    const serialized = try build_request(alloc, request, .{});
    defer alloc.free(serialized);
    const Observer = struct {
        flag: *std.atomic.Value(bool),
        count: usize = 0,
        fn emit(context: *anyopaque, event: stream_provider.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event == .content_delta) self.count += 1;
            self.flag.store(true, .seq_cst);
        }
    };
    var observer = Observer{ .flag = &cancelled };
    cancelled.store(false, .seq_cst);
    source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n");
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, .{ .context = &observer, .emit_fn = Observer.emit }, &cancelled, null));
    try std.testing.expectEqual(@as(usize, 1), observer.count);
}

fn test_allocation_paths(alloc: Allocator) !void {
    var request = test_tool_request();
    request.tool_choice = .required;
    const call: types.ToolCall = .{ .id = "functions/read:0", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" };
    request.messages = &.{ .{ .role = .assistant, .tool_calls = &.{call} }, .{ .role = .tool, .tool_call_id = call.id, .content = "result" } };
    const body = try build_request(alloc, request, .{ .tool_choice_mode = .send });
    defer mem_utils.free(alloc, body);
    var source = std.Io.Reader.fixed("data: " ++ test_text ++ "\n\ndata: " ++ test_call ++ "\n\ndata: " ++ test_tools_finish ++ "\n\ndata: [DONE]\n\n");
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, request, .{}, null, &cancelled, null);
    defer result.deinit(alloc);
}

test "chat completions allocation failure cleanup covers serialization framing reduction and result transfer" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, test_allocation_paths, .{});
}

test "chat completions name fragments preserve repeated bytes and shared prefixes" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.tools.additional_functions = &.{
        .{ .name = "read", .description = "Read." },
        .{ .name = "read_file", .description = "Read file." },
        .{ .name = "aa", .description = "Repeated bytes." },
    };
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"one\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}},{\"index\":1,\"id\":\"two\",\"function\":{\"name\":\"a\",\"arguments\":\"{}\"}}]}}]}");
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"_file\"}},{\"index\":1,\"function\":{\"name\":\"a\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("read_file", result.completed.completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("aa", result.completed.completion.tool_calls[1].name);
}

test "chat completions streams one tool start then its argument deltas" {
    const Log = struct {
        bytes: std.ArrayList(u8) = .empty,
        fn emit(raw: *anyopaque, event: stream_provider.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const line = switch (event) {
                .content_delta => |text| std.fmt.allocPrint(std.testing.allocator, "C:{s}\n", .{text}),
                .reasoning_delta => |text| std.fmt.allocPrint(std.testing.allocator, "R:{s}\n", .{text}),
                .tool_input_delta => |text| std.fmt.allocPrint(std.testing.allocator, "I:{s}\n", .{text}),
                .tool_started => |tool| std.fmt.allocPrint(std.testing.allocator, "T:{s}:{s}:{s}\n", .{ tool.id, tool.name, tool.arguments_json orelse "-" }),
            } catch unreachable;
            defer std.testing.allocator.free(line);
            self.bytes.appendSlice(std.testing.allocator, line) catch unreachable;
        }
    };
    const alloc = std.testing.allocator;
    const wire =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"pa\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"note\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"\",\"arguments\":\"th\\\":\\\"x\\\"}\"}}]}}]}\n\n" ++
        "data: " ++ test_tools_finish ++ "\n\ndata: [DONE]\n\n";
    var log: Log = .{};
    defer log.bytes.deinit(alloc);
    var source = std.Io.Reader.fixed(wire);
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, test_tool_request(), .{}, .{ .context = &log, .emit_fn = Log.emit }, &cancelled, null);
    defer result.deinit(alloc);
    // The start precedes any arguments; a chunk repeating the id and an empty
    // name fragment does not start the call again. Once the arguments form a
    // complete object, the start is reported once more with them, before finish.
    try std.testing.expectEqualStrings("T:call-1:read_file:-\nI:{\"pa\nC:note\nI:th\":\"x\"}\nT:call-1:read_file:{\"path\":\"x\"}\n", log.bytes.items);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", result.completed.completion.tool_calls[0].arguments_json);
}

test "chat completions accepts echoed models up to the request model limit" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.model = "m" ** configured_provider.max_model_bytes;
    const body = try build_request(alloc, request, .{});
    defer alloc.free(body);
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    const chunk = try std.fmt.allocPrint(alloc, "{{\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"ok\"}},\"finish_reason\":\"stop\"}}]}}", .{request.model});
    defer alloc.free(chunk);
    try test_accept(&reducer, chunk);
    try test_accept(&reducer, "[DONE]");
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
}

test "chat completions model bounds and serializer ignore external cancellation state" {
    const alloc = std.testing.allocator;
    var request = test_request();
    for ([_][]const u8{ " leading", "trailing ", "bad\xff", "m" ** (configured_provider.max_model_bytes + 1) }) |invalid| {
        request.model = invalid;
        try std.testing.expectError(error.InvalidModel, build_request(alloc, request, .{}));
    }
    request.model = "m" ** configured_provider.max_model_bytes;
    var cancelled = std.atomic.Value(bool).init(false);
    request.budget = .{ .cancel_flag = &cancelled };
    const before = try build_request(alloc, request, .{});
    defer alloc.free(before);
    cancelled.store(true, .seq_cst);
    const after = try build_request(alloc, request, .{});
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "chat completions missing tool fields sparse indexes and invalid identities fail closed" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { delta: []const u8, failure: Error, at_finish: bool = false }{
        .{ .delta = "{\"index\":0,\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}", .failure = error.InvalidToolCallId, .at_finish = true },
        .{ .delta = "{\"index\":0,\"id\":\"x\",\"function\":{\"arguments\":\"{}\"}}", .failure = error.InvalidToolName, .at_finish = true },
        .{ .delta = "{\"index\":1,\"id\":\"x\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}", .failure = error.InvalidToolCallId, .at_finish = true },
        .{ .delta = "{\"index\":0,\"id\":\"\"}", .failure = error.InvalidChunk },
        .{ .delta = "{\"index\":0,\"id\":7}", .failure = error.InvalidChunk },
        .{ .delta = "{\"index\":0,\"function\":{\"name\":3}}", .failure = error.InvalidChunk },
        .{ .delta = "{\"index\":0,\"function\":{\"arguments\":{}}}", .failure = error.InvalidChunk },
        .{ .delta = "{\"index\":999999999}", .failure = error.TooManyTools },
    };
    for (cases) |case| {
        var reducer = try Reducer.init(alloc, test_tool_request(), .{});
        defer reducer.deinit();
        const chunk = try std.mem.concat(alloc, u8, &.{ "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[", case.delta, "]}}]}" });
        defer alloc.free(chunk);
        if (case.at_finish) {
            try test_accept(&reducer, chunk);
            try std.testing.expectError(case.failure, test_finish(&reducer, test_tools_finish));
        } else try std.testing.expectError(case.failure, reducer.accept(chunk, false));
    }
}

test "chat completions repeated consistent identity preserves one call and selected names are owned" {
    const alloc = std.testing.allocator;
    var request = test_request();
    const name = try alloc.dupe(u8, "read_file");
    defer alloc.free(name);
    const function: model_tool_schema.FunctionSchema = .{ .name = name, .description = "Read." };
    request.tools.additional_functions = &.{function};
    var reducer = try Reducer.init(alloc, request, .{});
    defer reducer.deinit();
    @memset(name, 'x');
    try test_accept(&reducer, test_call);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"arguments\":\"\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.completed.completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", result.completed.completion.tool_calls[0].arguments_json);
}

test "chat completions usage conflicts late errors and post terminal data cannot succeed" {
    const alloc = std.testing.allocator;
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "{\"choices\":[],\"usage\":{\"prompt_tokens\":1}}");
        try std.testing.expectError(error.ConflictingIdentity, reducer.accept("{\"choices\":[],\"usage\":{\"prompt_tokens\":2}}", false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "{\"error\":{\"message\":\"late error\"}}");
        var result = try reducer.finish(false);
        defer result.deinit(alloc);
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, result.completed.completion.finish_reason.?);
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try std.testing.expectError(error.InconsistentFinishReason, reducer.accept(test_text, false));
    }
    {
        var reducer = try Reducer.init(alloc, test_request(), .{});
        defer reducer.deinit();
        try test_accept(&reducer, test_stop);
        try test_accept(&reducer, "[DONE]");
        try std.testing.expectError(error.StreamClosed, reducer.accept("[DONE]", false));
        try std.testing.expectError(error.StreamClosed, reducer.finish(false));
    }
}

test "chat completions exact wire and aggregate delta bounds include the terminal marker" {
    const alloc = std.testing.allocator;
    const wire = "data: " ++ test_text ++ "\n\ndata: " ++ test_stop ++ "\n\ndata: [DONE]\n\n";
    const cancelled = std.atomic.Value(bool).init(false);
    var source = std.Io.Reader.fixed(wire);
    var result = try consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = wire.len }, null, &cancelled, null);
    defer result.deinit(alloc);
    for ([_]struct { limits: Limits, failure: Error }{
        .{ .limits = .{ .total_wire_bytes = test_text.len }, .failure = error.StreamTooLarge },
        .{ .limits = .{ .events = 1 }, .failure = error.TooManyEvents },
        .{ .limits = .{ .content_bytes = 9 }, .failure = error.ContentTooLarge },
    }) |case| {
        var reducer = try Reducer.init(alloc, test_request(), case.limits);
        defer reducer.deinit();
        try test_accept(&reducer, test_text);
        try std.testing.expectError(case.failure, reducer.accept(test_text, false));
    }
    var reducer = try Reducer.init(alloc, test_tool_request(), .{ .arguments_bytes = 12 });
    defer reducer.deinit();
    try test_accept(&reducer, test_call);
    try std.testing.expectError(error.ArgumentsTooLarge, reducer.accept("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\" \"}}]}}]}", false));
}

test "chat completions accepts streamed arguments for a maximum-size file write" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"x\\\",\\\"content\\\":\\\"\"}}]}}]}");
    const content_bytes = 4 * 1024 * 1024;
    const chunk_bytes = 64 * 1024;
    const chunk = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"" ++ "x" ** chunk_bytes ++ "\"}}]}}]}";
    for (0..content_bytes / chunk_bytes) |_| try test_accept(&reducer, chunk);
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]}}]}");
    var result = try test_finish(&reducer, test_tools_finish);
    defer result.deinit(alloc);
    const calls = result.completed.completion.tool_calls;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqual(@as(usize, content_bytes + "{\"path\":\"x\",\"content\":\"\"}".len), calls[0].arguments_json.len);
}

test "chat completions prose resembling a call stays prose and cancellation after DONE wins" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"{\\\"name\\\":\\\"shell\\\",\\\"arguments\\\":{}}\"}}]}");
    var result = try test_finish(&reducer, test_stop);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.completed.completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"name\":\"shell\",\"arguments\":{}}", result.completed.completion.content.?);
    var cancelled = try Reducer.init(alloc, test_request(), .{});
    defer cancelled.deinit();
    try test_accept(&cancelled, test_stop);
    try test_accept(&cancelled, "[DONE]");
    try std.testing.expectError(error.Cancelled, cancelled.finish(true));
}

test "chat stream distinguishes role metadata from first tool name delta" {
    const alloc = std.testing.allocator;
    var evidence: stream_provider.AttemptEvidence = .{};
    var request = test_request();
    request.telemetry_evidence = &evidence;
    var cancelled: std.atomic.Value(bool) = .init(false);
    var metadata = std.Io.Reader.fixed(
        "data: {\"id\":\"m1\",\"model\":\"served-model\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n" ++
            "data: {\"id\":\"m1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
    );
    var empty = try consume_stream(alloc, &metadata, request, .{}, null, &cancelled, null);
    defer empty.deinit(alloc);
    try std.testing.expect(evidence.first_event_ms != null);
    try std.testing.expect(evidence.first_token_ms == null);
    try std.testing.expectEqualStrings("served-model", evidence.responseModel().?);
    evidence = .{};
    var tool = std.Io.Reader.fixed(
        "data: {\"id\":\"m2\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n" ++
            "data: {\"id\":\"m2\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n",
    );
    var with_tool = try consume_stream(alloc, &tool, request, .{}, null, &cancelled, null);
    defer with_tool.deinit(alloc);
    try std.testing.expect(evidence.first_event_ms != null);
    try std.testing.expect(evidence.first_token_ms != null);
    try std.testing.expect(evidence.first_token_ms.? >= evidence.first_event_ms.?);
}

test "chat completions decoded content obeys the exact aggregate byte limit" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 3, 2 }) |limit| {
        var reducer = try Reducer.init(alloc, test_request(), .{ .content_bytes = limit });
        defer reducer.deinit();
        try test_accept(&reducer, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"é\"}}]}");
        const tail = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}";
        if (limit == 3) {
            try test_accept(&reducer, tail);
            var result = try test_finish(&reducer, test_stop);
            defer result.deinit(alloc);
            try std.testing.expectEqualStrings("éx", result.completed.completion.content.?);
        } else {
            try std.testing.expectError(error.ContentTooLarge, reducer.accept(tail, false));
            try std.testing.expectError(error.StreamClosed, reducer.finish(false));
        }
    }
}

test "chat completions assembles escaped tool arguments across event and byte boundaries" {
    const alloc = std.testing.allocator;
    const arguments = "{\"path\":\"\\u00e9\\\"x\"}";
    const cancelled = std.atomic.Value(bool).init(false);
    for ([_]usize{ 0, 11, 13, arguments.len }) |split| for ([_]usize{ arguments.len, arguments.len - 1 }) |limit| {
        var wire: std.Io.Writer.Allocating = .init(alloc);
        defer wire.deinit();
        try wire.writer.writeAll("data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"function\":{\"name\":\"read_file\",\"arguments\":");
        try std.json.Stringify.value(arguments[0..split], .{}, &wire.writer);
        try wire.writer.writeAll("}}]}}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":");
        try std.json.Stringify.value(arguments[split..], .{}, &wire.writer);
        try wire.writer.writeAll("}}]}}]}\n\ndata: " ++ test_tools_finish ++ "\n\ndata: [DONE]\n\n");
        var fixed = std.Io.Reader.fixed(wire.written());
        var buffer: [1]u8 = undefined;
        var source = fixed.limited(.unlimited, &buffer);
        if (limit == arguments.len) {
            var result = try consume_stream(alloc, &source.interface, test_tool_request(), .{ .arguments_bytes = limit }, null, &cancelled, null);
            defer result.deinit(alloc);
            const calls = result.completed.completion.tool_calls;
            try std.testing.expectEqual(@as(usize, 1), calls.len);
            try std.testing.expectEqualStrings(arguments, calls[0].arguments_json);
            try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, calls[0].argument_integrity);
        } else try std.testing.expectError(error.ArgumentsTooLarge, consume_stream(alloc, &source.interface, test_tool_request(), .{ .arguments_bytes = limit }, null, &cancelled, null));
    };
}

test "chat completions SSE reducer does not accumulate per-event JSON ASTs in an arena allocator" {
    var stream_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer stream_arena.deinit();
    const alloc = stream_arena.allocator();
    var reducer = try Reducer.init(alloc, test_request(), .{});
    defer reducer.deinit();
    for (0..1000) |_| {
        _ = try reducer.accept("{\"id\":\"chatcmpl-1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a\"}}]}", false);
    }
    _ = try reducer.accept(test_stop, false);
    var result = try reducer.finish(false);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1000), result.completed.completion.content.?.len);
    // Without per-event scratch isolation, 1000 JSON ASTs would exceed 500 KiB.
    try std.testing.expect(stream_arena.queryCapacity() < 64 * 1024);
}
