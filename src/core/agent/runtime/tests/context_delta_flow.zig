//! Context that changes after the first request (runtime access, permission
//! mode, project context, skill catalog, matched skills) arrives as host
//! reminders at the request tail; every earlier request byte stays in place.

const std = @import("std");
const test_tier = @import("test_tier");
const types = @import("../../../shared/types.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const context_contract = @import("../../../workspace/context_contract.zig");
const workspace_access = @import("../../../workspace/workspace_access.zig");
const skill_runtime = @import("../../../skills/skill_runtime.zig");
const io_mod = @import("../../../shared/io.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const test_support = @import("support.zig");

const Allocator = std.mem.Allocator;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const Config = @import("../config.zig").Config;
const Protocol = configured_provider.Protocol;
const definitionFor = test_support.definitionFor;
const serializerFor = test_support.serializerFor;

/// Live host state the builtin transient overlay is rendered from.
var live_transient: context_contract.TransientContextInput = .{
    .workspace_root = "/tmp/workspace",
    .interactive = true,
    .permission_mode = .ask,
};

fn appendBuiltinTransient(_: *anyopaque, arena: Allocator, messages: *std.ArrayList(types.ChatMessage)) anyerror!void {
    try builtin_context.provider.appendTransient(live_transient, arena, messages);
}

const Harness = struct {
    agent: runtime_agent.Agent = .{},
    gateway: FakeGateway,
    hooks: FakeAgentRuntimeDeps,
    fixture: PromptFixture = .{},
    definition: configured_provider.Definition,

    fn init(self: *Harness, comptime protocol: Protocol, completions: []const FakeCompletion) void {
        const alloc = std.testing.allocator;
        self.* = .{
            .gateway = FakeGateway.init(alloc, completions),
            .hooks = FakeAgentRuntimeDeps.init(alloc),
            .definition = definitionFor(protocol),
        };
        self.gateway.serializer = serializerFor(&self.definition);
    }

    fn deinit(self: *Harness) void {
        self.agent.deinit(std.testing.allocator);
        self.hooks.deinit();
        self.gateway.deinit();
    }

    fn run(self: *Harness, config: Config, prompt: []const u8, snapshot: context_contract.GatheredContextSnapshot) !void {
        const before = self.hooks.history_turns.items.len;
        var job = self.fixture.job();
        job.prompt = @constCast(prompt);
        job.history = self.agent.history.items;
        job.context_snapshot = snapshot;
        var deps = self.hooks.deps();
        deps.agent_stream_provider = self.gateway.provider();
        deps.append_runtime_context = appendBuiltinTransient;
        try runtime_orchestrator.processAgentPrompt(
            &self.agent,
            &deps,
            null,
            test_support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), self.hooks.alloc, config.workspace_root),
            config,
            job,
        );
        try std.testing.expectEqual(before + 1, self.hooks.history_turns.items.len);
        try self.agent.appendHistoryEntry(self.hooks.alloc, self.hooks.history_turns.items[before]);
    }

    /// Each later request repeats every byte of the previous one through its
    /// final user prompt.
    fn expectAppendOnly(self: *Harness, comptime protocol: Protocol, prompts: []const []const u8) !void {
        const bodies = self.gateway.request_bodies.items;
        try std.testing.expectEqual(prompts.len, bodies.len);
        for (1..bodies.len) |index| {
            errdefer std.debug.print("{s}: request {d}\n", .{ @tagName(protocol), index });
            try test_support.expectPrefixThrough(protocol, bodies[index - 1], bodies[index], prompts[index - 1]);
        }
    }
};

fn snapshotWith(content: []u8) context_contract.GatheredContextSnapshot {
    return .{ .contribution = .{ .provider_id = @constCast("test.context"), .content = content } };
}

fn expectRuntimeAccessDeltas(comptime protocol: Protocol) !void {
    var h: Harness = undefined;
    h.init(protocol, &.{ .{ .content = "a1" }, .{ .content = "a2" }, .{ .content = "a3" } });
    defer h.deinit();
    const config = h.fixture.config();
    live_transient = .{ .workspace_root = "/tmp/workspace", .interactive = true, .permission_mode = .ask };

    try h.run(config, "first prompt", .{});
    live_transient.permission_mode = .auto;
    try h.run(config, "second prompt", .{});
    var entries = [_]workspace_access.Entry{.{ .path = @constCast("/tmp/extra-dir"), .saved = false, .command_line = true, .available = true, .active = true }};
    live_transient.access_scope = .{ .primary_directory = "/tmp/workspace", .additional_directories = &entries };
    try h.run(config, "third prompt", .{});

    try h.expectAppendOnly(protocol, &.{ "first prompt", "second prompt", "third prompt" });
    const last = h.gateway.request_bodies.items[2];
    errdefer std.debug.print("last body:\n{s}\n", .{last});
    // The first request's ask statement stays before history.
    const ask_at = std.mem.find(u8, last, "permission mode is ask") orelse return error.TestUnexpectedResult;
    const first_prompt_at = std.mem.find(u8, last, "first prompt").?;
    try std.testing.expect(ask_at < first_prompt_at);
    // The changes arrive after the prompt of the turn they were noticed in.
    const auto_at = std.mem.find(u8, last, "permission mode is auto") orelse return error.TestUnexpectedResult;
    const dir_at = std.mem.find(u8, last, "/tmp/extra-dir") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, last, "second prompt").? < auto_at and auto_at < std.mem.find(u8, last, "a2").?);
    try std.testing.expect(std.mem.find(u8, last, "third prompt").? < dir_at);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "permission mode is auto"));
    const second = h.hooks.history_turns.items[1].assistant.execution;
    try std.testing.expectEqual(types.HostReminderKind.runtime_access, second.steering[0].host_reminder.?.kind);
}

test "permission and access directory changes preserve earlier request bytes across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectRuntimeAccessDeltas(protocol);
    }
}

fn expectProjectContextDelta(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    var h: Harness = undefined;
    h.init(protocol, &.{ .{ .content = "a1" }, .{ .content = "a2" } });
    defer h.deinit();
    h.hooks.context_enabled = true;
    const config = h.fixture.config();
    live_transient = .{ .workspace_root = "/tmp/workspace", .interactive = true, .permission_mode = .ask };

    const unchanged = "<global-rules from=\"/home/u/.reirin/AGENTS.md\">\nGLOBAL_RULE_UNCHANGED\n</global-rules>";
    const first = try std.mem.concat(alloc, u8, &.{ unchanged, "\n\n<project-rules from=\"/tmp/workspace/AGENTS.md\">\nPROJECT_RULE_OLD\n</project-rules>" });
    defer alloc.free(first);
    const second = try std.mem.concat(alloc, u8, &.{ unchanged, "\n\n<project-rules from=\"/tmp/workspace/AGENTS.md\">\nPROJECT_RULE_NEW\n</project-rules>" });
    defer alloc.free(second);
    h.hooks.static_context_text = first;
    try h.run(config, "first prompt", snapshotWith(first));
    h.hooks.static_context_text = second;
    try h.run(config, "second prompt", snapshotWith(second));

    try h.expectAppendOnly(protocol, &.{ "first prompt", "second prompt" });
    const last = h.gateway.request_bodies.items[1];
    errdefer std.debug.print("last body:\n{s}\n", .{last});
    try std.testing.expect(std.mem.find(u8, last, "PROJECT_RULE_OLD").? < std.mem.find(u8, last, "first prompt").?);
    const new_at = std.mem.find(u8, last, "PROJECT_RULE_NEW") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, last, "second prompt").? < new_at);
    // Only the changed source is repeated.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "GLOBAL_RULE_UNCHANGED"));
    const reminder = h.hooks.history_turns.items[1].assistant.execution.steering[0];
    try std.testing.expectEqual(types.HostReminderKind.project_context, reminder.host_reminder.?.kind);
}

test "project instruction edits preserve earlier request bytes across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectProjectContextDelta(protocol);
    }
}

fn expectSkillDeltas(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "requested-workflow");
    var file = try tmp.dir.createFile(std.testing.io, "requested-workflow/SKILL.md", .{});
    try file.writeStreamingAll(std.testing.io, "---\nname: requested-workflow\ndescription: Requested workflow\n---\nREQUESTED_SKILL_CONTENT\n");
    file.close(std.testing.io);
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "requested-workflow");
    defer alloc.free(path);
    const first_skills = [_]skill_runtime.Skill{.{ .name = "requested-workflow", .description = "Requested workflow", .path = path, .source = .workspace_shared }};
    const second_skills = [_]skill_runtime.Skill{
        .{ .name = "requested-workflow", .description = "Requested workflow", .path = path, .source = .workspace_shared },
        .{ .name = "added-skill", .description = "ADDED_SKILL_DESCRIPTION", .path = "/tmp/skills/added-skill", .source = .global_reirin },
    };

    var h: Harness = undefined;
    h.init(protocol, &.{ .{ .content = "a1" }, .{ .content = "a2" }, .{ .content = "a3" } });
    defer h.deinit();
    var config = h.fixture.config();
    live_transient = .{ .workspace_root = "/tmp/workspace", .interactive = true, .permission_mode = .ask };
    config.skill_catalog = .{ .skills = &first_skills };

    try h.run(config, "first prompt", .{});
    try h.run(config, "Use $requested-workflow now", .{});
    config.skill_catalog = .{ .skills = &second_skills };
    try h.run(config, "third prompt", .{});

    try h.expectAppendOnly(protocol, &.{ "first prompt", "Use $requested-workflow now", "third prompt" });
    const last = h.gateway.request_bodies.items[2];
    errdefer std.debug.print("last body:\n{s}\n", .{last});
    const content_at = std.mem.find(u8, last, "REQUESTED_SKILL_CONTENT") orelse return error.TestUnexpectedResult;
    // Match the quoted reply: the random tmp path in the skill location can contain "a2".
    try std.testing.expect(std.mem.find(u8, last, "Use $requested-workflow now").? < content_at and content_at < std.mem.find(u8, last, "\"a2\"").?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, last, "REQUESTED_SKILL_CONTENT"));
    const added_at = std.mem.find(u8, last, "ADDED_SKILL_DESCRIPTION") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, last, "third prompt").? < added_at);
    try std.testing.expectEqual(types.HostReminderKind.skill, h.hooks.history_turns.items[1].assistant.execution.steering[0].host_reminder.?.kind);
}

test "skill and catalog changes preserve earlier request bytes across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectSkillDeltas(protocol);
    }
}

fn expectSubagentRegistryDeltas(comptime protocol: Protocol) !void {
    const child_state = @import("../../../subagent/child_state.zig");
    const session_store = @import("../../../session/session_store.zig");
    const tool_contracts = @import("../tool_contracts.zig");
    const RegistryChange = struct {
        store: child_state.Store,
        calls: usize = 0,

        fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) !tool_contracts.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const alloc = request.call_allocator;
            var lock = try self.store.acquireLock(alloc);
            defer lock.release();
            var registry = try self.store.load(alloc);
            defer registry.deinit(alloc);
            if (self.calls == 0) {
                try registry.appendPersistent(alloc, "named-child", "reviewer", "", .{
                    .id = @constCast("named-work"),
                    .message = @constCast("review task"),
                    .created_at_ms = 1,
                });
                try registry.appendOneOff(alloc, "anonymous-child", .{
                    .id = @constCast("anonymous-work"),
                    .message = @constCast("one-off task"),
                    .created_at_ms = 1,
                });
            } else {
                try registry.finish(alloc, 0, "named-child", "named-work", .cancelled, null);
                try registry.finish(alloc, 0, "anonymous-child", "anonymous-work", .cancelled, null);
            }
            try self.store.save(alloc, registry);
            self.calls += 1;
            return .{ .model_output = try request.result_allocator.dupe(u8, "registry change committed") };
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var sessions = try session_store.Store.initFromHome(alloc, root, root);
    defer sessions.deinit(alloc);
    var writable = try sessions.startWritableSession(alloc, .{
        .id = @constCast("registry-parent"),
        .origin_workspace_root = @constCast(root),
        .workspace_root = @constCast(root),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = @import("../../../session/session.zig").ConversationLanguage.literal("en"),
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .preferences = .{ .model = @constCast("parent-model"), .effort = .auto, .fast_mode = false },
    });
    defer writable.deinit(alloc);
    var change = RegistryChange{ .store = .{ .sessions = &sessions, .parent_id = "registry-parent" } };
    live_transient = .{
        .workspace_root = root,
        .interactive = true,
        .permission_mode = .ask,
        .subagent_registry = change.store,
    };
    defer live_transient = .{ .workspace_root = "/tmp/workspace", .interactive = true, .permission_mode = .ask };
    const create_call = [_]types.ToolCall{test_support.toolCall("create-observation", "read_file", "{\"path\":\"a\"}")};
    const cancel_call = [_]types.ToolCall{test_support.toolCall("cancel-observation", "read_file", "{\"path\":\"b\"}")};
    var h: Harness = undefined;
    h.init(protocol, &.{
        .{ .content = "Starting children.", .tool_calls = &create_call },
        .{ .content = "Waiting on children.", .tool_calls = &cancel_call },
        .{ .content = "Children stopped." },
    });
    defer h.deinit();
    h.hooks.execute_delegate = .{ .ctx = &change, .run = RegistryChange.execute };
    try h.run(h.fixture.config(), "registry prompt", .{});
    try std.testing.expectEqual(@as(usize, 2), change.calls);
    try h.expectAppendOnly(protocol, &.{ "registry prompt", "registry prompt", "registry prompt" });
    const bodies = h.gateway.request_bodies.items;
    try std.testing.expect(std.mem.find(u8, bodies[0], "<reirin-subagent-registry>") == null);
    const active_at = std.mem.lastIndexOf(u8, bodies[1], "<reirin-subagent-registry>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, bodies[1], "registry change committed").? < active_at);
    try std.testing.expect(std.mem.find(u8, bodies[1][active_at..], "distinct_children: 2") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bodies[1][active_at..], "phase: running"));
    const cancelled_at = std.mem.lastIndexOf(u8, bodies[2], "<reirin-subagent-registry>") orelse return error.TestUnexpectedResult;
    const cancelled = bodies[2][cancelled_at..];
    try std.testing.expect(std.mem.find(u8, cancelled, "distinct_children: 2") != null);
    try std.testing.expect(std.mem.find(u8, cancelled, "name: reviewer") != null);
    try std.testing.expect(std.mem.find(u8, cancelled, "name: agent 1") != null);
    try std.testing.expect(std.mem.find(u8, cancelled, "phase: idle") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, cancelled, "phase: finished"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, cancelled, "last_outcome: cancelled"));
    try std.testing.expect(std.mem.find(u8, cancelled, "phase: running") == null);
    const steering = h.hooks.history_turns.items[0].assistant.execution.steering;
    try std.testing.expectEqual(@as(usize, 2), steering.len);
    for (steering) |entry| try std.testing.expectEqual(types.HostReminderKind.runtime_access, entry.host_reminder.?.kind);
}

test "subagent registry changes preserve request prefixes across protocols" {
    try test_tier.requireSlow();
    // Each protocol exercises real parent-session creation, advisory locking,
    // capability reopens, and atomic registry replacement at both transitions.
    // Independent cases also exceed the fast budget; keep that durability
    // boundary rather than substituting scripted registry text.
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectSubagentRegistryDeltas(protocol);
    }
}
