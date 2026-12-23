//! Cache-safe dynamic MCP tools: once sent, a selected tool definition stays
//! listed in its first-sent position across turns, later selections append
//! at the end, and a tool whose server went away stays listed while calls to
//! it are rejected at admission.

const std = @import("std");
const types = @import("../../../shared/types.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const tool_mcp_runtime = @import("../../../tooling/tool_mcp_runtime.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const test_support = @import("support.zig");

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const toolCall = test_support.toolCall;
const Protocol = configured_provider.Protocol;
const definitionFor = test_support.definitionFor;
const serializerFor = test_support.serializerFor;
const expectPrefixThrough = test_support.expectPrefixThrough;

/// The serialized `tools` entries of a request body, in order.
fn toolEntries(alloc: std.mem.Allocator, body: []const u8) ![][]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools") orelse return alloc.alloc([]u8, 0);
    const out = try alloc.alloc([]u8, tools.array.items.len);
    // Anthropic moves its cache breakpoint marker to the last tool, as it
    // does for the last message; the definitions themselves must not move.
    for (tools.array.items, out) |*entry, *slot| {
        _ = entry.object.orderedRemove("cache_control");
        slot.* = try std.json.Stringify.valueAlloc(alloc, entry.*, .{});
    }
    return out;
}

fn freeEntries(alloc: std.mem.Allocator, entries: [][]u8) void {
    for (entries) |entry| alloc.free(entry);
    alloc.free(entries);
}

/// `earlier`'s tool list is an unchanged prefix of `later`'s.
fn expectToolsPrefixExtension(alloc: std.mem.Allocator, earlier: []const u8, later: []const u8) !usize {
    const before = try toolEntries(alloc, earlier);
    defer freeEntries(alloc, before);
    const after = try toolEntries(alloc, later);
    defer freeEntries(alloc, after);
    if (before.len > after.len) {
        std.debug.print("tool list shrank {d} -> {d}\n", .{ before.len, after.len });
        return error.TestUnexpectedResult;
    }
    for (before, after[0..before.len]) |a, b| try std.testing.expectEqualStrings(a, b);
    return after.len - before.len;
}

const binding: types.McpToolBinding = .{
    .runtime_generation = 1,
    .connection_generation = 1,
    .catalog_generation = 1,
    .auth_generation = 1,
};

/// Simulated MCP server state shared with the snapshot hook.
var server_a_connected = true;

fn snapshotDefinition(_: *anyopaque, _: std.mem.Allocator, name: []const u8, _: types.McpToolBinding) anyerror!tool_mcp_runtime.DefinitionSnapshot {
    if (std.mem.eql(u8, name, "mcp_fixture_a") and !server_a_connected) return .unavailable;
    return .current;
}

fn runTurn(
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    fixture: *PromptFixture,
    prompt: []const u8,
) !void {
    const before = hooks.history_turns.items.len;
    var job = fixture.job();
    job.prompt = @constCast(prompt);
    job.history = agent.history.items;
    job.permission_mode = .auto;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.snapshot_mcp_definition = snapshotDefinition;
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    try runtime_orchestrator.processAgentPrompt(
        agent,
        &deps,
        null,
        test_support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), hooks.alloc, config.workspace_root),
        config,
        job,
    );
    try std.testing.expectEqual(before + 1, hooks.history_turns.items.len);
    try agent.appendHistoryEntry(hooks.alloc, hooks.history_turns.items[before]);
}

fn expectDynamicToolsAppendOnly(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    server_a_connected = true;
    const select_a = [_]types.ToolCall{toolCall("select_a", "find_tool", "{\"name\":\"mcp_fixture_a\"}")};
    const call_a = [_]types.ToolCall{toolCall("call_a", "mcp_fixture_a", "{}")};
    const select_b = [_]types.ToolCall{toolCall("select_b", "find_tool", "{\"name\":\"mcp_fixture_b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &select_a },
        .{ .content = "first answer" },
        .{ .tool_calls = &call_a },
        .{ .content = "second answer" },
        .{ .tool_calls = &select_b },
        .{ .content = "third answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{ .once, .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{
            .model_output = "selected a",
            .selected_dynamic_tools = &.{.{ .name = "mcp_fixture_a", .schema_json = "{\"name\":\"mcp_fixture_a\",\"description\":\"Tool A\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}", .mcp_binding = binding }},
        } },
        .{ .result = .{
            .model_output = "selected b",
            .selected_dynamic_tools = &.{.{ .name = "mcp_fixture_b", .schema_json = "{\"name\":\"mcp_fixture_b\",\"description\":\"Tool B\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}", .mcp_binding = binding }},
        } },
    };
    var fixture = PromptFixture{};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    errdefer {
        std.debug.print("{s}: {d} bodies, executed={d}\n", .{ @tagName(protocol), gateway.request_bodies.items.len, hooks.executed_names.items.len });
        for (gateway.request_bodies.items, 0..) |body, index| std.debug.print("--- body {d}\n{s}\n", .{ index, body[@max(body.len, 900) - 900 ..] });
    }
    try runTurn(&agent, &gateway, &hooks, &fixture, "first prompt");
    // The server disconnects between turns; the tool stays listed.
    server_a_connected = false;
    try runTurn(&agent, &gateway, &hooks, &fixture, "second prompt");
    try runTurn(&agent, &gateway, &hooks, &fixture, "third prompt");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 6), bodies.len);
    try std.testing.expect(std.mem.find(u8, bodies[0], "Tool A") == null);
    // Selection appends the tool after the request that selected it.
    try std.testing.expectEqual(@as(usize, 1), try expectToolsPrefixExtension(alloc, bodies[0], bodies[1]));
    // Next turn re-sends it unchanged even though its server is gone.
    try std.testing.expectEqual(@as(usize, 0), try expectToolsPrefixExtension(alloc, bodies[1], bodies[2]));
    try expectPrefixThrough(protocol, bodies[1], bodies[2], "selected a");
    try std.testing.expectEqual(@as(usize, 0), try expectToolsPrefixExtension(alloc, bodies[2], bodies[3]));
    try expectPrefixThrough(protocol, bodies[2], bodies[3], "second prompt");
    // The call to the unavailable tool is rejected at admission.
    try std.testing.expect(std.mem.find(u8, bodies[3], "currently unavailable") != null);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    for (hooks.executed_names.items) |name| try std.testing.expectEqualStrings("find_tool", name);
    // A later selection appends after every tool sent earlier.
    try std.testing.expectEqual(@as(usize, 0), try expectToolsPrefixExtension(alloc, bodies[3], bodies[4]));
    try expectPrefixThrough(protocol, bodies[3], bodies[4], "find a current alternative.");
    try std.testing.expectEqual(@as(usize, 1), try expectToolsPrefixExtension(alloc, bodies[4], bodies[5]));
    const a_at = std.mem.find(u8, bodies[5], "Tool A") orelse return error.TestUnexpectedResult;
    const b_at = std.mem.find(u8, bodies[5], "Tool B") orelse return error.TestUnexpectedResult;
    try std.testing.expect(a_at < b_at);
}

test "dynamic MCP tools append without reviving unavailable tools across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectDynamicToolsAppendOnly(protocol);
    }
}

fn expectMcpServerChangeAppendOnly(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    const completions = [_]FakeCompletion{ .{ .content = "first answer" }, .{ .content = "second answer" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.static_context_text = "<mcp_servers>\n  <server name=\"linear\" state=\"authentication_required\" />\n</mcp_servers>\n";
    var fixture = PromptFixture{};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurn(&agent, &gateway, &hooks, &fixture, "first prompt");
    // The server connects late: the host's fresh section would differ, but
    // the pinned prefix keeps the first bytes and the change is a reminder.
    hooks.static_context_text = "<mcp_servers>\n  <server name=\"linear\" state=\"ready\" tools=\"74\" />\n</mcp_servers>\n";
    try std.testing.expect(try agent.recordHostReminder(.mcp, "MCP servers changed since earlier in this session:\n  linear: authentication_required -> ready (74 tools)\n", "mcp_servers:1"));
    try runTurn(&agent, &gateway, &hooks, &fixture, "second prompt");

    const bodies = gateway.request_bodies.items;
    try expectPrefixThrough(protocol, bodies[0], bodies[1], "first prompt");
    try std.testing.expect(std.mem.find(u8, bodies[1], "tools=\\\"74\\\"") == null);
    const reminder_at = std.mem.find(u8, bodies[1], "authentication_required -> ready") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, bodies[1], "second prompt").? < reminder_at);
}

test "late MCP server connections preserve earlier request bytes across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectMcpServerChangeAppendOnly(protocol);
    }
}
