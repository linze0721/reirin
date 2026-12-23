//! A saved conversation resumes with exactly the provider prefix it sent.
const std = @import("std");
const test_tier = @import("test_tier");
const types = @import("../../../shared/types.zig");
const io_mod = @import("../../../shared/io.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const session_store = @import("../../../session/session_store.zig");
const session_codec = @import("../../../session/session_codec.zig");
const child_state = @import("../../../subagent/child_state.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const chat_completions = @import("../../../../providers/chat_completions.zig");
const runtime_agent = @import("../agent.zig");
const orchestrator = @import("../orchestrator.zig");
const Config = @import("../config.zig").Config;
const support = @import("support.zig");

fn registryOverlay(alloc: std.mem.Allocator, store: child_state.Store, workspace: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try builtin_context.provider.appendTransient(.{
        .workspace_root = workspace,
        .interactive = true,
        .permission_mode = .ask,
        .subagent_registry = store,
    }, arena, &messages);
    // The built-in provider appends the durable registry after its other
    // runtime overlays. Exercise those actual registry bytes, not a fixture.
    return alloc.dupe(u8, messages.items[messages.items.len - 1].content.?);
}

fn runTurn(
    agent: *runtime_agent.Agent,
    gateway: *support.FakeGateway,
    hooks: *support.FakeAgentRuntimeDeps,
    fixture: *support.PromptFixture,
    config: Config,
    prompt: []const u8,
) !void {
    const before = hooks.history_turns.items.len;
    var job = fixture.job();
    job.prompt = @constCast(prompt);
    job.history = agent.history.items;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    try orchestrator.processAgentPrompt(
        agent,
        &deps,
        null,
        support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), hooks.alloc, config.workspace_root),
        config,
        job,
    );
    try std.testing.expectEqual(before + 1, hooks.history_turns.items.len);
    try agent.appendHistoryEntry(hooks.alloc, hooks.history_turns.items[before]);
}

fn requestArray(body: []const u8, comptime key: []const u8) !?[]const u8 {
    const marker = "\"" ++ key ++ "\":[";
    const start = (std.mem.find(u8, body, marker) orelse return null) + marker.len - 1;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (body[start..], start..) |byte, index| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                quoted = false;
            }
            continue;
        }
        switch (byte) {
            '"' => quoted = true,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return body[start .. index + 1];
            },
            else => {},
        }
    }
    return error.TestUnexpectedResult;
}

fn expectRequestPrefix(earlier: []const u8, later: []const u8) !void {
    // Compare wire slices, not decoded/re-encoded JSON: field order, null
    // content and escaping are part of the provider's cached bytes too.
    const old_messages = (try requestArray(earlier, "messages")) orelse return error.TestUnexpectedResult;
    const new_messages = (try requestArray(later, "messages")) orelse return error.TestUnexpectedResult;
    const prefix = old_messages[0 .. old_messages.len - 1];
    try std.testing.expect(new_messages.len > old_messages.len);
    try std.testing.expectEqualStrings(prefix, new_messages[0..prefix.len]);
    try std.testing.expectEqual(@as(u8, ','), new_messages[prefix.len]);
    const old_tools = try requestArray(earlier, "tools");
    const new_tools = try requestArray(later, "tools");
    try std.testing.expectEqual(old_tools != null, new_tools != null);
    if (old_tools) |tools| try std.testing.expectEqualStrings(tools, new_tools.?);
}

test "resume cache preserves provider messages tools and pinned registry after two saved turns" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initFromHome(alloc, home, home);
    defer store.deinit(alloc);
    const parent_id = "01J00000000000000000000000";
    const initial = session_codec.DurableSessionState{
        .id = @constCast(parent_id),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .preferences = .{ .provider = support.fakeProviderId(), .model = @constCast("anthropic/claude-opus-4.6"), .effort = .literal("auto"), .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var saved = try store.startWritableSession(alloc, initial);
    var saved_open = true;
    defer if (saved_open) saved.deinit(alloc);
    const registry_store = child_state.Store{ .sessions = &store, .parent_id = parent_id };
    var registry = try child_state.Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    // An empty registry emits no overlay; pin a populated snapshot instead.
    try registry.appendIdlePersistent(alloc, "01J00000000000000000000003", "planner", "Plan the changes.", .{
        .snapshot_id = "resume-snapshot",
        .source_child_id = parent_id,
    });
    try registry_store.save(alloc, registry);
    const original_overlay = try registryOverlay(alloc, registry_store, home);
    defer alloc.free(original_overlay);

    const definition = configured_provider.Definition{
        .id = "local",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1/v1",
        .auth = .none,
    };
    const calls = [_]types.ToolCall{support.toolCall("resume-read", "read_file", "{\"path\":\"sample.txt\"}")};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "first answer" },
        .{ .content = "second answer" },
        .{ .content = "resumed answer" },
    });
    defer gateway.deinit();
    gateway.serializer = chat_completions.bundle(&definition).agent_stream.?;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.runtime_context_text = original_overlay;
    hooks.static_context_text = "project context before resume";
    hooks.default_model_capabilities.image_input_support = .non_native;
    var fixture = support.PromptFixture{ .workspace_root = home };
    var config = fixture.config();
    config.tool_result_dir = home;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    config.git_style_prompt = "fixed git style";
    config.output_style_prompt = "fixed output style";
    var live: runtime_agent.Agent = .{};
    defer live.deinit(alloc);
    try runTurn(&live, &gateway, &hooks, &fixture, config, "first prompt");
    try std.testing.expect(live.history.items[0].assistant.execution.tool_steps[0].assistant == null);

    try registry.appendIdlePersistent(alloc, "01J00000000000000000000001", "reviewer", "Review the changes.", .{
        .snapshot_id = "resume-snapshot",
        .source_child_id = parent_id,
    });
    try registry_store.save(alloc, registry);
    const second_overlay = try registryOverlay(alloc, registry_store, home);
    defer alloc.free(second_overlay);
    hooks.runtime_context_text = second_overlay;
    try runTurn(&live, &gateway, &hooks, &fixture, config, "second prompt");
    for (hooks.history_turns.items, 2..) |turn, timestamp| {
        _ = try saved.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = turn,
        } }, @intCast(timestamp));
    }
    saved.deinit(alloc);
    saved_open = false;

    // The child state advances while the process is absent. Resume must
    // retain the old system snapshot and deliver this change only at the tail.
    try registry.appendIdlePersistent(alloc, "01J00000000000000000000002", "tester", "Check the changes.", .{
        .snapshot_id = "resume-snapshot",
        .source_child_id = parent_id,
    });
    try registry_store.save(alloc, registry);
    const resumed_overlay = try registryOverlay(alloc, registry_store, home);
    defer alloc.free(resumed_overlay);
    hooks.runtime_context_text = resumed_overlay;
    hooks.static_context_text = "project context after resume";
    config.git_style_prompt = "git style after resume";
    config.output_style_prompt = "output style after resume";
    // A cold provider catalog does not know the main model's image support;
    // the explicitly configured look fallback is still usable.
    hooks.default_model_capabilities.image_input_support = .unknown;
    var loaded = try store.resumeForWrite(alloc, parent_id);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.state.history.len);
    try std.testing.expect(loaded.state.history[0].assistant.execution.tool_steps[0].assistant == null);
    var resumed: runtime_agent.Agent = .{};
    defer resumed.deinit(alloc);
    try resumed.restoreHistory(alloc, loaded.state.history);
    try runTurn(&resumed, &gateway, &hooks, &fixture, config, "third prompt");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 4), bodies.len);
    try expectRequestPrefix(bodies[1], bodies[2]);
    try expectRequestPrefix(bodies[2], bodies[3]);
    // Verify the changed registry was actually delivered, rather than merely
    // suppressed to keep the prefix stable.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bodies[3], .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    var found_current_registry = false;
    const changed_instructions = [_][]const u8{
        config.git_style_prompt,
        config.output_style_prompt,
    };
    var found_instructions: [changed_instructions.len]bool = @splat(false);
    var saw_third_prompt = false;
    for (messages) |entry| {
        const role = entry.object.get("role").?.string;
        const content = entry.object.get("content") orelse continue;
        if (content != .string) continue;
        if (std.mem.eql(u8, content.string, "third prompt")) saw_third_prompt = true;
        if (std.mem.find(u8, content.string, resumed_overlay) != null) {
            try std.testing.expect(saw_third_prompt);
            try std.testing.expect(!std.mem.eql(u8, role, "system"));
            found_current_registry = true;
        }
        for (changed_instructions, 0..) |instruction, index| {
            if (std.mem.find(u8, content.string, instruction) == null) continue;
            try std.testing.expect(saw_third_prompt);
            try std.testing.expect(!std.mem.eql(u8, role, "system"));
            found_instructions[index] = true;
        }
    }
    try std.testing.expect(found_current_registry);
    for (found_instructions) |found| try std.testing.expect(found);
}

test "resuming an old coding prompt rebuilds the provider prefix" {
    const alloc = std.testing.allocator;
    const legacy_code_style = "# Code style: occamist\nChoose the simple code style.";
    const legacy_git_style = "# Git style: laconic\nUse a very short commit subject.";
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "The fixture is ready." }});
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture: support.PromptFixture = .{};
    const route = fixture.job();
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restorePersistedConversationState(.{
        .prefix = .{ .provider = route.provider.label(), .model = route.model, .messages = &.{ legacy_code_style, legacy_git_style } },
        .parts = &.{.{ .key = "code_style", .pinned = legacy_code_style, .last = legacy_code_style }},
    });
    var config = fixture.config();
    config.git_style_prompt = builtin_context.prompt_policy.git_style_prompt;

    try runTurn(&agent, &gateway, &hooks, &fixture, config, "Confirm the fixture is ready.");

    try support.expectGatewayPromptTextCount(&gateway, 0, legacy_code_style, 0);
    try support.expectGatewayPromptTextCount(&gateway, 0, legacy_git_style, 0);
}

test "resume cache preserves code system instruction bytes after tool selection changes" {
    if (!@import("../code_action.zig").supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const session_log = @import("../../../session/session_log.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "session");
    defer dir.close();
    const definition = configured_provider.Definition{
        .id = "local",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1/v1",
        .auth = .none,
    };
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "first code answer" },
        .{ .content = "second code answer" },
        .{ .content = "resumed code answer" },
    });
    defer gateway.deinit();
    gateway.serializer = chat_completions.bundle(&definition).agent_stream.?;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    var live: runtime_agent.Agent = .{};
    defer live.deinit(alloc);
    try runTurn(&live, &gateway, &hooks, &fixture, config, "first code prompt");
    config.advertised_tool_names = &.{"shell"};
    config.advertised_functions = &.{builtin_tools.shell.model_schema};
    try runTurn(&live, &gateway, &hooks, &fixture, config, "second code prompt");
    {
        const file = try dir.dir.createFile(std.testing.io, "events.jsonl", .{
            .read = true,
            .permissions = io_mod.private_file_permissions,
        });
        var writer = try session_log.ConversationWriter.init(alloc, file);
        defer writer.deinit();
        for (hooks.history_turns.items, 1..) |turn, timestamp| {
            try writer.appendHistoryTurn(alloc, @intCast(timestamp), turn);
        }
    }
    const history = try session_log.loadConversationHistoryRange(alloc, &dir, 0, 2);
    defer types.freeHistoryTurnSlice(alloc, history);
    var resumed: runtime_agent.Agent = .{};
    defer resumed.deinit(alloc);
    try resumed.restoreHistory(alloc, history);
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    try runTurn(&resumed, &gateway, &hooks, &fixture, config, "third code prompt");
    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 3), bodies.len);
    try expectRequestPrefix(bodies[0], bodies[1]);
    try expectRequestPrefix(bodies[1], bodies[2]);
}
