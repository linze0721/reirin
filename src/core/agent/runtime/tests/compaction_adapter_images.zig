//! Real configured-adapter assertions for compaction's native image boundary.
const std = @import("std");
const types = @import("../../../shared/types.zig");
const streams = @import("../../stream_provider.zig");
const definitions = @import("../../../config/configured_provider.zig");
const chat = @import("../../../../providers/chat_completions.zig");
const responses = @import("../../../../providers/responses_adapter.zig");
const anthropic = @import("../../../../providers/anthropic_adapter.zig");
const snapcompact = @import("../../../snapcompact/snapcompact.zig");
const archive = @import("../snapcompact_compaction.zig");

pub fn adapter(definition: *const definitions.Definition) streams.Provider {
    return switch (definition.protocol) {
        .@"openai-chat-completions" => chat.bundle(definition).agent_stream.?,
        .@"openai-responses" => responses.bundle(definition).agent_stream.?,
        .@"anthropic-messages" => anthropic.bundle(definition).agent_stream.?,
    };
}

/// Inspects native wire parts, not a fake image serializer. Checks all PNG bytes
/// in order, exact fidelity hints, and the absence of tool advertisements.
pub fn checkImages(alloc: std.mem.Allocator, body: []const u8, frames: []const types.ImageAttachment, detail: ?[]const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("tools") == null);
    try std.testing.expect(root.get("response_format") == null);
    const messages = (root.get("input") orelse root.get("messages").?).array.items;
    var count: usize = 0;
    for (messages) |message| {
        const parts = message.object.get("content") orelse message.object.get("output") orelse continue;
        if (parts != .array) continue;
        for (parts.array.items) |part| {
            const kind = part.object.get("type").?.string;
            var encoded: []const u8 = undefined;
            var actual_detail: ?std.json.Value = null;
            if (std.mem.eql(u8, kind, "image_url") or std.mem.eql(u8, kind, "input_image")) {
                const image = if (std.mem.eql(u8, kind, "image_url")) part.object.get("image_url").?.object else part.object;
                const url = (image.get("url") orelse image.get("image_url").?).string;
                const prefix = "data:image/png;base64,";
                try std.testing.expect(std.mem.startsWith(u8, url, prefix));
                encoded = url[prefix.len..];
                actual_detail = image.get("detail");
            } else if (std.mem.eql(u8, kind, "image")) {
                const source = part.object.get("source").?.object;
                try std.testing.expectEqualStrings("base64", source.get("type").?.string);
                try std.testing.expectEqualStrings("image/png", source.get("media_type").?.string);
                encoded = source.get("data").?.string;
                actual_detail = part.object.get("detail");
            } else continue;
            try std.testing.expect(count < frames.len);
            const expected = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(frames[count].inline_data.?.len));
            defer alloc.free(expected);
            _ = std.base64.standard.Encoder.encode(expected, frames[count].inline_data.?);
            try std.testing.expectEqualStrings(expected, encoded);
            if (detail) |value| {
                try std.testing.expect(actual_detail != null);
                try std.testing.expectEqualStrings(value, actual_detail.?.string);
            } else try std.testing.expect(actual_detail == null);
            count += 1;
        }
    }
    try std.testing.expectEqual(frames.len, count);
}

test "native image detail applies to user and tool image parts in OpenAI protocols" {
    const alloc = std.testing.allocator;
    const rendered = (try archive.render(alloc, &.{.{ .role = .assistant, .content = "pixel source" }}, snapcompact.resolveShape("", .anthropic), 100_000, null)).rendered;
    defer archive.freeRendered(alloc, rendered);
    const bytes = rendered.frames[0].inline_data.?;
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    const calls = [_]types.ToolCall{.{ .id = "read", .name = "read_file", .arguments_json = "{}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "inspect", .images = rendered.frames },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "read", .tool_name = "read_file", .content = "tool image", .tool_result_memory = .{ .tool_images = &.{.{ .data = encoded, .mime_type = @constCast("image/png") }} } },
    };
    for ([_]definitions.Protocol{ .@"openai-chat-completions", .@"openai-responses" }) |protocol| {
        const definition = definitions.Definition{ .id = "fixture", .protocol = protocol, .base_url = "http://127.0.0.1:1/v1", .auth = .none };
        const body = (try adapter(&definition).buildRequest(alloc, .{
            .model = "fixture-model",
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = .{},
            .image_detail = .original,
        })).?;
        defer alloc.free(body);
        try checkImages(alloc, body, &.{ rendered.frames[0], rendered.frames[0] }, "original");
    }
}
