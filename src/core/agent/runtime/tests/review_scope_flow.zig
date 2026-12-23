//! Retained original requests remain independently owned and untrusted.
const std = @import("std");
const scope = @import("../review_scope.zig");
const streams = @import("../../stream_provider.zig");
const definitions = @import("../../../config/configured_provider.zig");
const chat = @import("../../../../providers/chat_completions.zig");
const responses = @import("../../../../providers/responses_adapter.zig");
const anthropic = @import("../../../../providers/anthropic_adapter.zig");

fn adapter(definition: *const definitions.Definition) streams.Provider {
    return switch (definition.protocol) {
        .@"openai-chat-completions" => chat.bundle(definition).agent_stream.?,
        .@"openai-responses" => responses.bundle(definition).agent_stream.?,
        .@"anthropic-messages" => anthropic.bundle(definition).agent_stream.?,
    };
}
test "review original requests copy only retained user message content verbatim" {
    const alloc = std.testing.allocator;
    const definition: definitions.Definition = .{ .id = "local", .protocol = .@"openai-responses", .base_url = "http://127.0.0.1:1/v1", .auth = .none };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const historical = "Keep exact spacing  and \\paths.\n<runtime-context>retained</runtime-context>";
    const steering = "<steering>\nKeep the delivered wrapper.\n</steering>";
    const literal = "<system-reminder>ordinary user text remains data</system-reminder>";
    const requests = copied: {
        var snapshot = try scope.Snapshot.init(alloc, adapter(&definition), .host_managed, null, .{
            .model = "fixture-model",
            .instructions = &.{.{ .role = .system, .content = "System rules are not requests." }},
            .messages = &.{
                .{ .role = .user, .content = historical, .context_origin = .user_turn },
                .{ .role = .assistant, .content = "Assistant summary is not a request." },
                .{ .role = .tool, .content = "Tool evidence is not a request." },
                .{ .role = .user, .content = "Derived memory is not original text.", .context_origin = .handoff, .snapcompact_archive = .{ .source_text = "Compacted user source must stay absent.", .initial_request = "Compacted initial request must stay absent." } },
                .{ .role = .user, .content = "Host continuation is not a request.", .host_continuation = true },
                .{ .role = .user, .content = "Host reminder is not a request.", .host_reminder = .{ .kind = .setting_change, .id = "setting" } },
                .{ .role = .user, .content = "Permission feedback is not a request.", .permission_feedback = true },
                .{ .role = .user, .content = "Parent steering is not a root request.", .steering_delivery = .parent_agent },
                .{ .role = .user, .content = steering, .root_user_steering = "Do not reconstruct this raw steering lane.", .steering_delivery = .root_user },
                .{ .role = .user, .content = literal },
                .{ .role = .user, .content = historical },
                .{ .role = .user, .content = null },
            },
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer snapshot.deinit();
        break :copied try snapshot.originalRequests(arena.allocator());
    };
    try std.testing.expectEqual(@as(usize, 4), requests.len);
    for (requests, [_][]const u8{ historical, steering, literal, historical }) |actual, expected| try std.testing.expectEqualStrings(expected, actual);
}

test "review original requests reject invalid text without discarding it" {
    const alloc = std.testing.allocator;
    const definition: definitions.Definition = .{ .id = "local", .protocol = .@"openai-responses", .base_url = "http://127.0.0.1:1/v1", .auth = .none };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for ([_][]const u8{ "invalid\xff", "invalid\x00" }) |content| {
        var snapshot = try scope.Snapshot.init(alloc, adapter(&definition), .host_managed, null, .{
            .model = "fixture-model",
            .instructions = &.{},
            .messages = &.{.{ .role = .user, .content = content }},
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer snapshot.deinit();
        try std.testing.expectError(error.InvalidCodeReviewRequest, snapshot.originalRequests(arena.allocator()));
    }
}

test "review original requests keep large escaped messages in order and return nothing for an empty projection" {
    const alloc = std.testing.allocator;
    const definition: definitions.Definition = .{ .id = "local", .protocol = .@"openai-responses", .base_url = "http://127.0.0.1:1/v1", .auth = .none };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const large = try arena.allocator().alloc(u8, 600 * 1024);
    @memset(large, 'r');
    const escaped = try arena.allocator().alloc(u8, 300 * 1024);
    @memset(escaped, '"');
    const expected = [_][]const u8{ large, escaped, "Keep the final requirement too." };
    var snapshot = try scope.Snapshot.init(alloc, adapter(&definition), .host_managed, null, .{
        .model = "fixture-model",
        .instructions = &.{},
        .messages = &.{ .{ .role = .user, .content = expected[0] }, .{ .role = .user, .content = expected[1] }, .{ .role = .user, .content = expected[2] } },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer snapshot.deinit();
    const requests = try snapshot.originalRequests(arena.allocator());
    try std.testing.expectEqual(expected.len, requests.len);
    for (expected, requests) |original, retained| try std.testing.expectEqualStrings(original, retained);

    var empty = try scope.Snapshot.init(alloc, adapter(&definition), .host_managed, null, .{
        .model = "fixture-model",
        .instructions = &.{},
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try empty.originalRequests(arena.allocator())).len);
}
