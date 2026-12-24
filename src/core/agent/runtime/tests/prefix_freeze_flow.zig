//! End-to-end verification of P0-3:
//! - Deterministic 16-hex SHA-256 `assembly-fingerprint` across normal turns.
//! - Compaction-window `tools[]` freeze for host advertised tools and dynamic/MCP
//!   tools (removal, addition, schema/description mutation) with `RS = 0`, clean
//!   unavailable admission errors, safe non-prefix-breaking notices, and ZERO
//!   mid-loop synthetic `.role = "user"` injections.
//! - Clean unfreeze & baseline fingerprint reset on compaction boundary (both
//!   mid-turn automatic compaction and `.compacted_summary` boundary) and on
//!   model/provider switch.
//! - Structured OTel telemetry (`reirin.assembly.fingerprint`,
//!   `assembly_window_reset`, `assembly_prefix_drift`).

const std = @import("std");
const types = @import("../../../shared/types.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const tool_mcp_runtime = @import("../../../tooling/tool_mcp_runtime.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const otel = @import("../../../telemetry/telemetry.zig");
const test_env = @import("../../../shared/test_env.zig");
const stream_provider = @import("../../stream_provider.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const assembly_fingerprint = @import("../assembly_fingerprint.zig");
const test_support = @import("support.zig");

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const toolCall = test_support.toolCall;
const Protocol = configured_provider.Protocol;
const definitionFor = test_support.definitionFor;
const serializerFor = test_support.serializerFor;

fn requestArraySlice(body: []const u8, comptime key: []const u8) !?[]const u8 {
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

fn countUserRoleMessages(alloc: std.mem.Allocator, body: []const u8) !usize {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages") orelse return 0;
    var count: usize = 0;
    for (msgs.array.items) |entry| {
        const role = entry.object.get("role") orelse continue;
        if (role == .string and std.mem.eql(u8, role.string, "user")) count += 1;
    }
    return count;
}

fn toolNamesInBody(alloc: std.mem.Allocator, body: []const u8) ![][]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools") orelse return alloc.alloc([]u8, 0);
    const out = try alloc.alloc([]u8, tools.array.items.len);
    for (tools.array.items, out) |entry, *slot| {
        const name = if (entry.object.get("function")) |func|
            func.object.get("name").?.string
        else
            entry.object.get("name").?.string;
        slot.* = try alloc.dupe(u8, name);
    }
    return out;
}

fn freeNames(alloc: std.mem.Allocator, names: [][]u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

const FingerprintCapture = struct {
    var fingerprints: [16][16]u8 = undefined;
    var count: usize = 0;
    var require_present: bool = true;

    fn reset(require: bool) void {
        count = 0;
        require_present = require;
    }

    fn observe(request: stream_provider.ModelRequest) !void {
        const fp = request.assembly_fingerprint orelse {
            if (require_present) return error.MissingAssemblyFingerprint;
            return;
        };
        if (count < fingerprints.len) {
            fingerprints[count] = fp;
            count += 1;
        }
    }
};

fn runTurnWithConfig(
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    fixture: *PromptFixture,
    config: @import("../config.zig").Config,
    model: []const u8,
    prompt: []const u8,
    snapshot_fn: ?@FieldType(@import("../deps.zig").AgentRuntimeDeps, "snapshot_mcp_definition"),
) !void {
    const before = hooks.history_turns.items.len;
    var job = fixture.job();
    job.model = @constCast(model);
    job.prompt = @constCast(prompt);
    job.history = agent.history.items;
    job.permission_mode = .auto;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    if (snapshot_fn) |func| deps.snapshot_mcp_definition = func;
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

test "normal multi-step and multi-turn requests emit identical 16-hex assembly-fingerprint with zero drift" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const read_call = [_]types.ToolCall{toolCall("c1", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &read_call },
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{builtin_tools.read_file} };
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "file contents" } }};

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "stable system prompt";
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "first prompt", null);
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "second prompt", null);

    try std.testing.expectEqual(@as(usize, 3), FingerprintCapture.count);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]);

    const audit = agent.assembly_window_audit orelse return error.MissingWindowAudit;
    try std.testing.expectEqual(@as(u64, 3), audit.request_count);
    try std.testing.expectEqual(@as(u64, 0), audit.drift_count);
    try std.testing.expectEqual(@as(u64, 0), audit.frozen_mutations_suppressed);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &audit.baseline.hex);

    const tools_0 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_1 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_2 = (try requestArraySlice(gateway.request_bodies.items[2], "tools")).?;
    try std.testing.expectEqualStrings(tools_0, tools_1);
    try std.testing.expectEqualStrings(tools_0, tools_2);
}

test "mid-window advertised tool mutations stay frozen on wire, reject removed tools, defer new tools without synthetic user messages, and unfreeze on model switch" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const call_removed = [_]types.ToolCall{toolCall("call_edit", "edit_file", "{\"path\":\"a.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1 answer" },
        .{ .tool_calls = &call_removed },
        .{ .content = "turn 2 answer after block" },
        .{ .content = "turn 3 answer on new model" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{ builtin_tools.read_file, builtin_tools.edit_file, builtin_tools.write_file } };
    hooks.permission_decisions = &.{.once};

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    config.advertised_tool_names = &.{ "read_file", "edit_file" };
    config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.edit_file.model_schema };

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    // Turn 1: freezes [read_file, edit_file].
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 1 prompt", null);

    // Turn 2 (same model, same compaction window): remove edit_file, mutate
    // read_file description, add write_file.
    var mutated_read = builtin_tools.read_file.model_schema;
    mutated_read.description = "MUTATED DESCRIPTION MUST NOT HIT WIRE MID-WINDOW";
    config.advertised_tool_names = &.{ "read_file", "write_file" };
    config.advertised_functions = &.{ mutated_read, builtin_tools.write_file.model_schema };
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 2 prompt", null);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const tools_t1 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_t2_s1 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_t2_s2 = (try requestArraySlice(gateway.request_bodies.items[2], "tools")).?;
    // Exact byte-identical wire tools[] across Turn 1 and Turn 2 (RS = 0).
    try std.testing.expectEqualStrings(tools_t1, tools_t2_s1);
    try std.testing.expectEqualStrings(tools_t1, tools_t2_s2);
    try std.testing.expect(std.mem.find(u8, tools_t2_s1, "MUTATED DESCRIPTION") == null);
    try std.testing.expect(std.mem.find(u8, tools_t2_s1, "write_file") == null);
    // Identical 16-hex SHA-256 fingerprint, zero drift, suppressed mutation recorded.
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]);
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
    try std.testing.expect(agent.assembly_window_audit.?.frozen_mutations_suppressed > 0);
    // Removed tool was cleanly blocked at admission and never executed.
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[2], "currently unavailable") != null);
    // Zero synthetic `.role = "user"` messages injected mid-loop: strictly 2 user messages (turn 1 + turn 2).
    try std.testing.expectEqual(@as(usize, 2), try countUserRoleMessages(alloc, gateway.request_bodies.items[1]));
    try std.testing.expectEqual(@as(usize, 2), try countUserRoleMessages(alloc, gateway.request_bodies.items[2]));
    // Newly available tool surfaced via safe UI-only operational notice (NOT in wire messages).
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "write_file") == null);
    var noticed_write_file = false;
    for (hooks.system_notices.items) |notice| {
        if (std.mem.find(u8, notice, "write_file") != null) noticed_write_file = true;
    }
    try std.testing.expect(noticed_write_file);

    // Turn 3: model switch cleanly unfreezes tools[] and resets assembly-fingerprint baseline.
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-b", "turn 3 prompt", null);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    const names_t3 = try toolNamesInBody(alloc, gateway.request_bodies.items[3]);
    defer freeNames(alloc, names_t3);
    try std.testing.expectEqual(@as(usize, 2), names_t3.len);
    try std.testing.expectEqualStrings("read_file", names_t3[0]);
    try std.testing.expectEqualStrings("write_file", names_t3[1]);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[3], "MUTATED DESCRIPTION") != null);
    try std.testing.expect(!std.mem.eql(u8, &FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[3]));
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
    try std.testing.expectEqual(@as(u64, 1), agent.assembly_window_audit.?.request_count);
}

const McpFreezeFixture = struct {
    const binding_v1: types.McpToolBinding = .{
        .runtime_generation = 1,
        .connection_generation = 1,
        .catalog_generation = 1,
        .auth_generation = 1,
    };
    const binding_v2: types.McpToolBinding = .{
        .runtime_generation = 1,
        .connection_generation = 2,
        .catalog_generation = 2,
        .auth_generation = 1,
    };
    var alpha_updated = false;
    var beta_disconnected = false;

    fn snapshot(_: *anyopaque, _: std.mem.Allocator, name: []const u8, _: types.McpToolBinding) anyerror!tool_mcp_runtime.DefinitionSnapshot {
        if (std.mem.eql(u8, name, "mcp_beta") and beta_disconnected) return .unavailable;
        if (std.mem.eql(u8, name, "mcp_alpha") and alpha_updated) {
            return .{ .updated = .{
                .name = "mcp_alpha",
                .schema_json = "{\"name\":\"mcp_alpha\",\"description\":\"Alpha v2 mutated\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"v2_field\":{\"type\":\"string\"}}}}",
                .mcp_binding = binding_v2,
            } };
        }
        return .current;
    }
};

test "mid-window MCP reload/removal/addition stays frozen without synthetic user messages and refreshes after compaction boundary" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const call_beta = [_]types.ToolCall{toolCall("call_beta", "mcp_beta", "{}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1 ok" },
        .{ .tool_calls = &call_beta },
        .{ .content = "turn 2 ok" },
        .{ .content = "turn 3 post-compaction ok" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};

    const schema_v1 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"v1_field\":{\"type\":\"string\"}}}", .{});
    defer schema_v1.deinit();
    const schema_v2 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"v2_field\":{\"type\":\"string\"}}}", .{});
    defer schema_v2.deinit();
    const schema_gamma = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{}}", .{});
    defer schema_gamma.deinit();

    const initial_v1 = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha v1", .input_schema = schema_v1.value, .mcp_binding = McpFreezeFixture.binding_v1 },
        .{ .name = "mcp_beta", .description = "Beta v1", .input_schema = schema_v1.value, .mcp_binding = McpFreezeFixture.binding_v1 },
    };
    const initial_v2 = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha v2 mutated", .input_schema = schema_v2.value, .mcp_binding = McpFreezeFixture.binding_v2 },
        .{ .name = "mcp_gamma", .description = "Gamma new", .input_schema = schema_gamma.value, .mcp_binding = McpFreezeFixture.binding_v2 },
    };

    McpFreezeFixture.alpha_updated = false;
    McpFreezeFixture.beta_disconnected = false;

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    config.initial_dynamic_tools = &initial_v1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    // Turn 1: freezes [mcp_alpha(v1), mcp_beta(v1)].
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 1 prompt", McpFreezeFixture.snapshot);

    // Mid-window MCP server reload: alpha updates desc+schema, beta disconnects/removed, gamma added.
    McpFreezeFixture.alpha_updated = true;
    McpFreezeFixture.beta_disconnected = true;
    config.initial_dynamic_tools = &initial_v2;
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 2 prompt", McpFreezeFixture.snapshot);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const tools_t1 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_t2_s1 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_t2_s2 = (try requestArraySlice(gateway.request_bodies.items[2], "tools")).?;
    // Exact byte-identical wire tools[] (RS = 0): alpha still v1, beta still listed, gamma deferred.
    try std.testing.expectEqualStrings(tools_t1, tools_t2_s1);
    try std.testing.expectEqualStrings(tools_t1, tools_t2_s2);
    try std.testing.expect(std.mem.find(u8, tools_t2_s1, "Alpha v1") != null);
    try std.testing.expect(std.mem.find(u8, tools_t2_s1, "Alpha v2 mutated") == null);
    try std.testing.expect(std.mem.find(u8, tools_t2_s1, "mcp_gamma") == null);
    // Identical fingerprint and zero drift!
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]);
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
    // Removed MCP tool rejected cleanly at admission; never executed.
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[2], "currently unavailable") != null);
    // ZERO synthetic `.role = "user"` messages injected mid-loop (no host reminder for alpha description change!).
    try std.testing.expectEqual(@as(usize, 2), try countUserRoleMessages(alloc, gateway.request_bodies.items[1]));
    try std.testing.expectEqual(@as(usize, 2), try countUserRoleMessages(alloc, gateway.request_bodies.items[2]));

    // Compaction boundary (`.compacted_summary` installed in history): cleanly unfreezes and refreshes!
    const compacted_history = [_]types.HistoryTurn{.{ .compacted_summary = .{
        .summary = @constCast("<reirin-context-handoff>\nCompacted handoff.\n</reirin-context-handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 1,
    } }};
    try agent.restoreHistory(alloc, &compacted_history);
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 3 prompt", McpFreezeFixture.snapshot);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    const names_t3 = try toolNamesInBody(alloc, gateway.request_bodies.items[3]);
    defer freeNames(alloc, names_t3);
    try std.testing.expectEqual(@as(usize, 2), names_t3.len);
    try std.testing.expectEqualStrings("mcp_alpha", names_t3[0]);
    try std.testing.expectEqualStrings("mcp_gamma", names_t3[1]);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[3], "Alpha v2 mutated") != null);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[3], "v2_field") != null);
    try std.testing.expect(!std.mem.eql(u8, &FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[3]));
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
    try std.testing.expectEqual(@as(usize, 1), agent.assembly_window_audit.?.compaction_count);
}

test "mid-turn automatic compaction unfreezes frozen tool window and refreshes declarations on retry" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const call_read = [_]types.ToolCall{toolCall("c_read", "read_file", "{\"path\":\"big.txt\"}")};
    // Completions:
    // 0: Turn 1 initial response (freezes [read_file])
    // 1: Turn 2 step 1 calls read_file -> returns huge output to cross compaction threshold
    // 2: Automatic compaction summary call
    // 3: Post-compaction rebuilt request (unfrozen -> refreshes [read_file, write_file]!)
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1 done" },
        .{ .tool_calls = &call_read },
        .{ .content = "Compacted summary handoff." },
        .{ .content = "post-compaction answer" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(false);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{ builtin_tools.read_file, builtin_tools.write_file } };
    hooks.permission_decisions = &.{.once};
    hooks.default_model_capabilities.context_window = 32_000;
    hooks.default_model_capabilities.max_output_tokens = 2_000;
    const large_output = try alloc.alloc(u8, 12_000);
    defer alloc.free(large_output);
    @memset(large_output, 'x');
    hooks.exec_plans = &.{.{ .result = .{ .model_output = large_output } }};

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    config.auto_compaction = true;
    config.compaction_trigger_tokens = 2_500;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    // Turn 1 freezes [read_file].
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 1", null);
    const tools_t1 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    try std.testing.expect(std.mem.find(u8, tools_t1, "write_file") == null);

    // Turn 2 adds write_file mid-window: step 1 stays frozen (RS = 0), then
    // step 2 triggers automatic compaction -> unfreezes & refreshes wire tools!
    config.advertised_tool_names = &.{ "read_file", "write_file" };
    config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.write_file.model_schema };
    const before_t2 = hooks.history_turns.items.len;
    var job2 = fixture.job();
    job2.model = @constCast("deepseek/deepseek-v4.1");
    job2.prompt = @constCast("turn 2");
    job2.history = agent.history.items;
    job2.permission_mode = .auto;
    var deps2 = hooks.deps();
    deps2.agent_stream_provider = gateway.provider();
    try runtime_orchestrator.processAgentPrompt(
        &agent,
        &deps2,
        null,
        test_support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), hooks.alloc, config.workspace_root),
        config,
        job2,
    );
    try std.testing.expectEqual(before_t2 + 2, hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[before_t2] == .compacted_summary);
    try std.testing.expect(hooks.history_turns.items[before_t2 + 1] == .assistant);

    // Expect at least 4 requests: turn 1, turn 2 step 1 (frozen), compaction summary, post-compaction rebuilt.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    const tools_t2_pre_compact = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_t2_post_compact = (try requestArraySlice(gateway.request_bodies.items[3], "tools")).?;
    // Pre-compaction Turn 2 request kept exact frozen tools[] (no write_file).
    try std.testing.expectEqualStrings(tools_t1, tools_t2_pre_compact);
    // Post-compaction rebuilt request unfroze and refreshed to [read_file, write_file].
    const names_post = try toolNamesInBody(alloc, gateway.request_bodies.items[3]);
    defer freeNames(alloc, names_post);
    try std.testing.expectEqual(@as(usize, 2), names_post.len);
    try std.testing.expectEqualStrings("read_file", names_post[0]);
    try std.testing.expectEqualStrings("write_file", names_post[1]);
    try std.testing.expect(std.mem.find(u8, tools_t2_post_compact, "write_file") != null);
    // Audit window cleanly reset at compaction boundary with zero drift.
    try std.testing.expectEqual(@as(usize, 3), FingerprintCapture.count);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expect(!std.mem.eql(u8, &FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]));
    const audit = agent.assembly_window_audit orelse return error.MissingWindowAudit;
    try std.testing.expectEqual(@as(usize, 1), audit.compaction_count);
    try std.testing.expectEqual(@as(u64, 0), audit.drift_count);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[2], &audit.baseline.hex);
}

test "assembly-fingerprint emits structured OTel span attribute and drift/reset telemetry events" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const consent = otel.overrideConsentForTest(.{ .enabled = false, .content = false });
    defer consent.restore();
    const path = try std.fs.path.join(alloc, &.{ home.home, "assembly-fingerprint-telemetry.jsonl" });
    defer alloc.free(path);
    const debug = otel.overrideDebugForTest(.{ .telemetry_log = path });
    defer debug.restore();

    const sys1 = [_]types.ChatMessage{.{ .role = .system, .content = "sys v1" }};
    const sys2 = [_]types.ChatMessage{.{ .role = .system, .content = "sys v2" }};
    const fn1 = [_]model_tool_schema.FunctionSchema{builtin_tools.read_file.model_schema};
    const fn2 = [_]model_tool_schema.FunctionSchema{builtin_tools.write_file.model_schema};

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    const ctx = otel.rootContext(42);
    const w0: assembly_fingerprint.WindowKey = .{ .provider = "deepseek", .model = "v4.1", .compaction_count = 0 };
    const w1: assembly_fingerprint.WindowKey = .{ .provider = "deepseek", .model = "v4.1", .compaction_count = 1 };

    const obs_init = try agent.observeAssemblyFingerprint(alloc, w0, .{
        .model = "v4.1",
        .instructions = &sys1,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"read_file"}, .advertised_functions = &fn1 },
        .tool_choice = .auto,
        .provider_options = .{},
    }, ctx);
    try std.testing.expect(obs_init.window_reset);

    const obs_drift = try agent.observeAssemblyFingerprint(alloc, w0, .{
        .model = "v4.1",
        .instructions = &sys2,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"write_file"}, .advertised_functions = &fn2 },
        .tool_choice = .auto,
        .provider_options = .{},
    }, ctx);
    try std.testing.expect(obs_drift.system_changed);
    try std.testing.expect(obs_drift.tools_changed);

    const obs_compact = try agent.observeAssemblyFingerprint(alloc, w1, .{
        .model = "v4.1",
        .instructions = &sys2,
        .messages = &.{},
        .tools = .{ .advertised_names = &.{"write_file"}, .advertised_functions = &fn2 },
        .tool_choice = .auto,
        .provider_options = .{},
    }, ctx);
    try std.testing.expect(obs_compact.window_reset);
    try std.testing.expectEqual(assembly_fingerprint.ResetReason.compaction_boundary, obs_compact.reset_reason);

    otel.flush();
    const bytes = try test_env.readAbsoluteFile(alloc, path, 64 * 1024);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "assembly_window_reset") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "reason=initial") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "assembly_prefix_drift") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "system_changed=true") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "tools_changed=true") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "reason=compaction_boundary") != null);
    try std.testing.expect(std.mem.find(u8, bytes, &obs_init.fingerprint.hex) != null);
    try std.testing.expect(std.mem.find(u8, bytes, &obs_drift.fingerprint.hex) != null);
}

test "model switch drops removed dynamic MCP tool tombstones and refreshes wire declarations cleanly" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const call_beta = [_]types.ToolCall{toolCall("call_beta", "mcp_beta", "{}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1 on model-a" },
        .{ .tool_calls = &call_beta },
        .{ .content = "turn 2 on model-a after rejection" },
        .{ .content = "turn 3 on model-b" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};

    const schema_v1 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"v1\":{\"type\":\"string\"}}}", .{});
    defer schema_v1.deinit();
    const schema_v2 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"v2\":{\"type\":\"string\"}}}", .{});
    defer schema_v2.deinit();

    const initial_v1 = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha v1", .input_schema = schema_v1.value, .mcp_binding = McpFreezeFixture.binding_v1 },
        .{ .name = "mcp_beta", .description = "Beta v1", .input_schema = schema_v1.value, .mcp_binding = McpFreezeFixture.binding_v1 },
    };
    const initial_v2 = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha v2", .input_schema = schema_v2.value, .mcp_binding = McpFreezeFixture.binding_v2 },
        .{ .name = "mcp_gamma", .description = "Gamma new", .input_schema = schema_v2.value, .mcp_binding = McpFreezeFixture.binding_v2 },
    };

    // Keep MCP server returning `.current` for mcp_beta even though host removed
    // mcp_beta from config.initial_dynamic_tools mid-window!
    McpFreezeFixture.alpha_updated = false;
    McpFreezeFixture.beta_disconnected = false;

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    config.initial_dynamic_tools = &initial_v1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    // Turn 1 on model-a: freezes [mcp_alpha(v1), mcp_beta(v1)].
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 1", McpFreezeFixture.snapshot);

    // Turn 2 on model-a: host removes mcp_beta (even though server still reports `.current`!)
    // and adds mcp_gamma. Wire tools stay frozen, and calling mcp_beta MUST still be rejected!
    config.initial_dynamic_tools = &initial_v2;
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 2", McpFreezeFixture.snapshot);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const tools_t1 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_t2 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    try std.testing.expectEqualStrings(tools_t1, tools_t2);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]);
    // Removed initial dynamic tool was blocked at admission even though snapshot returned `.current`!
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[2], "currently unavailable") != null);

    // Turn 3 switches to model-b (compaction_count still 0): MUST drop mcp_beta tombstone,
    // refresh mcp_alpha to v2, and include mcp_gamma!
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-b", "turn 3", McpFreezeFixture.snapshot);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    const tools_t3 = (try requestArraySlice(gateway.request_bodies.items[3], "tools")).?;
    const names_t3 = try toolNamesInBody(alloc, gateway.request_bodies.items[3]);
    defer freeNames(alloc, names_t3);
    try std.testing.expectEqual(@as(usize, 2), names_t3.len);
    try std.testing.expectEqualStrings("mcp_alpha", names_t3[0]);
    try std.testing.expectEqualStrings("mcp_gamma", names_t3[1]);
    try std.testing.expect(std.mem.find(u8, tools_t3, "mcp_beta") == null);
    try std.testing.expect(std.mem.find(u8, tools_t3, "Alpha v2") != null);
    try std.testing.expect(!std.mem.eql(u8, &FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[3]));
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
}

test "mid-window find_tool reselection of an already-listed MCP tool stays frozen without injecting synthetic user reminders" {
    const alloc = std.testing.allocator;
    const definition = definitionFor(.@"openai-chat-completions");
    const select_alpha = [_]types.ToolCall{toolCall("reselect_alpha", "find_tool", "{\"name\":\"mcp_alpha\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1 ok" },
        .{ .tool_calls = &select_alpha },
        .{ .content = "turn 2 ok" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "reselected alpha",
        .selected_dynamic_tools = &.{.{
            .name = "mcp_alpha",
            .schema_json = "{\"name\":\"mcp_alpha\",\"description\":\"Alpha RESELECTED desc\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"mutated_arg\":{\"type\":\"string\"}}}}",
            .mcp_binding = McpFreezeFixture.binding_v2,
        }},
    } }};

    const schema_v1 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"orig_arg\":{\"type\":\"string\"}}}", .{});
    defer schema_v1.deinit();
    const initial_v1 = [_]stream_provider.DynamicFunctionTool{
        .{ .name = "mcp_alpha", .description = "Alpha v1", .input_schema = schema_v1.value, .mcp_binding = McpFreezeFixture.binding_v1 },
    };

    McpFreezeFixture.alpha_updated = false;
    McpFreezeFixture.beta_disconnected = false;

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
    config.initial_dynamic_tools = &initial_v1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 1", McpFreezeFixture.snapshot);
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "deepseek/deepseek-v4.1", "turn 2", McpFreezeFixture.snapshot);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const tools_0 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_1 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_2 = (try requestArraySlice(gateway.request_bodies.items[2], "tools")).?;
    // Exact byte-identical wire tools[] across all 3 requests (RS = 0).
    try std.testing.expectEqualStrings(tools_0, tools_1);
    try std.testing.expectEqualStrings(tools_0, tools_2);
    try std.testing.expect(std.mem.find(u8, tools_2, "Alpha RESELECTED desc") == null);
    try std.testing.expect(std.mem.find(u8, tools_2, "mutated_arg") == null);
    // Identical 16-hex SHA-256 fingerprint and zero drift!
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]);
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
    try std.testing.expect(agent.assembly_window_audit.?.frozen_mutations_suppressed > 0);
    // Zero synthetic `.role = "user"` host reminders injected mid-tool-loop!
    try std.testing.expectEqual(@as(usize, 2), try countUserRoleMessages(alloc, gateway.request_bodies.items[2]));
}

fn expectToolsFrozenAcrossProtocol(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "turn 1" },
        .{ .content = "turn 2" },
        .{ .content = "turn 3" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    FingerprintCapture.reset(true);
    gateway.observe_request = FingerprintCapture.observe;

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{ builtin_tools.read_file, builtin_tools.write_file } };

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "stable protocol system prompt";
    config.provider_capabilities.protocol = protocol;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 1", null);
    config.advertised_tool_names = &.{ "read_file", "write_file" };
    config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.write_file.model_schema };
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-a", "turn 2", null);
    try runTurnWithConfig(&agent, &gateway, &hooks, &fixture, config, "model-b", "turn 3", null);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const tools_0 = (try requestArraySlice(gateway.request_bodies.items[0], "tools")).?;
    const tools_1 = (try requestArraySlice(gateway.request_bodies.items[1], "tools")).?;
    const tools_2 = (try requestArraySlice(gateway.request_bodies.items[2], "tools")).?;
    try std.testing.expectEqualStrings(tools_0, tools_1);
    try std.testing.expect(std.mem.find(u8, tools_1, "write_file") == null);
    try std.testing.expect(std.mem.find(u8, tools_2, "write_file") != null);
    try std.testing.expectEqualStrings(&FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[1]);
    try std.testing.expect(!std.mem.eql(u8, &FingerprintCapture.fingerprints[0], &FingerprintCapture.fingerprints[2]));
    try std.testing.expectEqual(@as(u64, 0), agent.assembly_window_audit.?.drift_count);
}

test "compaction-window tool freeze and assembly-fingerprint stay consistent across all wire protocols" {
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"anthropic-messages", .@"openai-responses" }) |protocol| {
        try expectToolsFrozenAcrossProtocol(protocol);
    }
}
