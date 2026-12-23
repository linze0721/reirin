const std = @import("std");
const codec = @import("chat_completions_protocol.zig");
const http = @import("configured_http.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const Allocator = std.mem.Allocator;

pub fn build(raw: ?*anyopaque, alloc: Allocator, raw_request: streams.RequestData) ![]u8 {
    const definition = http.definition_at(raw);
    var vision_slot: http.VisionSlot = undefined;
    const identity = http.bound_identity(definition);
    const request = try http.prepareRequest(raw_request, &vision_slot, identity);
    var cache_key_buffer: http.PromptCacheKey = undefined;
    const metadata = definition.model(request.model);
    return codec.build_request(alloc, request, .{
        .tool_choice_mode = definition.tool_choice_mode,
        .provider = &identity,
        .prompt_cache_key = http.promptCacheKey(&cache_key_buffer, definition, request.model, request.instructions),
        .temperature = if (metadata) |model| model.temperature else null,
        .top_p = if (metadata) |model| model.top_p else null,
        .max_tokens = if (metadata) |model| model.max_tokens else null,
    });
}

test "chat completions adapter binds replay to endpoint authority and wires projection" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    var changed_registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:5678/v1","auth":{"type":"none"}}}
    );
    defer changed_registry.deinit(alloc);
    const definition = registry.get("local").?;
    const adapter = bundle(definition).agent_stream.?;
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = bundle(definition).model_catalog.?.provider_id, .model = "model" },
        .parts_json = "{\"reasoning_details\":[{\"signature\":\"signed\"}],\"_tool_call_ids\":[]}",
    };
    const request: streams.RequestData = .{
        .model = "model",
        .instructions = &.{.{ .role = .system, .content = "instructions" }},
        .messages = &.{.{ .role = .assistant, .content = "answer", .provider_replay = replay }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const matching = try adapter.build_request_fn.?(adapter.context, alloc, request);
    defer alloc.free(matching);
    try std.testing.expect(std.mem.find(u8, matching, "reasoning_details") != null);
    const other = bundle(changed_registry.get("local").?).agent_stream.?;
    const stripped = try other.build_request_fn.?(other.context, alloc, request);
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "reasoning_details") == null);
    try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
}

test "chat completions adapter prompt_cache_key tracks system prompt and honors opt-out" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\"off":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"},"prompt_cache_key":false}}
    );
    defer registry.deinit(alloc);
    const key_of = struct {
        fn get(a: Allocator, adapter: streams.Provider, model: []const u8, user_text: []const u8) !?[]u8 {
            const body = try adapter.build_request_fn.?(adapter.context, a, .{
                .model = model,
                .instructions = &.{.{ .role = .system, .content = "instructions" }},
                .messages = &.{.{ .role = .user, .content = user_text }},
                .tool_choice = .auto,
                .provider_options = .{},
            });
            defer a.free(body);
            var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
            defer parsed.deinit();
            const key = parsed.value.object.get("prompt_cache_key") orelse return null;
            return try a.dupe(u8, key.string);
        }
    }.get;
    const adapter = bundle(registry.get("local").?).agent_stream.?;
    const first = (try key_of(alloc, adapter, "model", "hello")).?;
    defer alloc.free(first);
    const later = (try key_of(alloc, adapter, "model", "another turn")).?;
    defer alloc.free(later);
    try std.testing.expectEqualStrings(first, later);
    const other_model = (try key_of(alloc, adapter, "model-2", "hello")).?;
    defer alloc.free(other_model);
    try std.testing.expect(!std.mem.eql(u8, first, other_model));
    const disabled = bundle(registry.get("off").?).agent_stream.?;
    try std.testing.expect(try key_of(alloc, disabled, "model", "hello") == null);
}

test "chat completions adapter sends wire controls for the selected model" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"https://example.test/v1","auth":{"type":"none"},"model_metadata":{
        \\"tuned":{"temperature":0.25,"top_p":0.5,"max_tokens":256,"max_output_tokens":1024},"untuned":{"max_output_tokens":1024}}}}
    );
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("local").?).agent_stream.?;
    for ([_][]const u8{ "tuned", "untuned", "unknown" }) |model| {
        const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
            .model = model,
            .messages = &.{.{ .role = .user, .content = "hi" }},
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        if (std.mem.eql(u8, model, "tuned")) {
            try std.testing.expectEqual(@as(f64, 0.25), fields.get("temperature").?.float);
            try std.testing.expectEqual(@as(f64, 0.5), fields.get("top_p").?.float);
            try std.testing.expectEqual(@as(i64, 256), fields.get("max_tokens").?.integer);
        } else {
            try std.testing.expect(fields.get("temperature") == null);
            try std.testing.expect(fields.get("top_p") == null);
            try std.testing.expect(fields.get("max_tokens") == null);
        }
        try std.testing.expect(fields.get("max_output_tokens") == null and fields.get("max_completion_tokens") == null);
    }
}

/// Context is the borrowed credential, masked out of in-stream error details.
pub fn consume(raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
    return http.consumeCodecStream(codec, raw, alloc, reader, request);
}

const Shared = http.Adapter(.{ .build = build, .consume = consume, .select_replay = codec.project_replay, .reasoning_dropped = "associated_calls_removed" });
pub const bundle = Shared.bundle;
pub const project_replay = Shared.project_replay;
