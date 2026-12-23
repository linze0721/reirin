//! Product regressions migrated from the retired interactive App engine.
//! The binding is test-only access to the owning engine's private callbacks.
const std = @import("std");
const io = @import("../../shared/io.zig");
const types = @import("../../shared/types.zig");
const worker = @import("../../agent/worker_runtime.zig");
const permissions = @import("../../permissions/permissions.zig");
const admission = @import("../../tooling/tool_admission.zig");
const projection = @import("../../tooling/tool_projection.zig");
const builtins = @import("../../../builtins/tools.zig");
const diff = @import("../../output/diff.zig");
const mutation = @import("../../tooling/file_mutation.zig");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const transcript = @import("../transcript.zig");
const support = @import("../../agent/runtime/tests/support.zig");
const runtime = @import("runtime.zig");
const Allocator = std.mem.Allocator;

const Capture = struct {
    events: std.ArrayList(worker.WorkerEvent) = .empty,
    fail: bool = false,

    fn deliver(raw: *anyopaque, event: worker.WorkerEvent) !void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.fail) return error.TestPublicationFailure;
        const copy = try worker.dupeWorkerEvent(std.testing.allocator, event);
        errdefer worker.freeWorkerEvent(std.testing.allocator, copy);
        try self.events.append(std.testing.allocator, copy);
    }

    fn deinit(self: *Capture) void {
        for (self.events.items) |event| worker.freeWorkerEvent(std.testing.allocator, event);
        self.events.deinit(std.testing.allocator);
    }
};

fn discardRpc(_: ?*anyopaque, _: []const u8) !void {}

const preview_lines = [_]diff.PreviewLine{
    .{ .op = .deletion, .old_line = 1, .text = "before" },
    .{ .op = .addition, .new_line = 1, .text = "after" },
};

fn handoff() mutation.CommittedFileHandoff {
    var result = mutation.CommittedFileHandoff.init(.{
        .path = "tracked.txt",
        .lines = &preview_lines,
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    }, .{ .kind = .edit, .raw_path = "/tmp/workspace/tracked.txt", .previous_content = "before\n", .committed_at_ms = 42 });
    result.full_view = .{ .after_content = "after\n", .lifecycle_id = .{ .turn_id = 42, .call_id = "committed" } };
    return result;
}

fn formatDiff(alloc: Allocator, full_alloc: Allocator, source: mutation.CommittedFileHandoff) !diff.DiffEntryPayload {
    return diff.formatFileChangePayload(alloc, full_alloc, source.preview, source.tracker.previous_content, if (source.full_view) |snapshot| .{
        .after_content = snapshot.after_content,
        .lifecycle_id = snapshot.lifecycle_id,
    } else null, .{});
}

fn committedTerminal() types.ToolLifecycleEvent {
    return .{ .terminal = .{
        .id = .{ .turn_id = 42, .call_id = "committed" },
        .outcome = .{ .kind = .completed, .summary = "written" },
        .result_memory = .{ .committed_file_presentation = .{
            .path = "tracked.txt",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = "before\n",
            .after_content = "after\n",
            .lifecycle_id = .{ .turn_id = 42, .call_id = "committed" },
        } },
    } };
}

pub fn Tests(comptime Engine: type) type {
    return struct {
        fn context(state: *runtime.ServerState) Engine.Context {
            return .{ .alloc = std.testing.allocator, .state = state, .session_id = "session_1", .active_turn_id = 42 };
        }

        test "host queued config freezes compaction controls in tokens" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            const initial = Engine.buildConfig(&state, &state.active_session.?, .{ .custom_tool_guidance = "" }, false);
            state.auto_compaction = false;
            state.compaction_trigger_k = 64;
            const next = Engine.buildConfig(&state, &state.active_session.?, .{ .custom_tool_guidance = "" }, false);
            try std.testing.expect(initial.auto_compaction);
            try std.testing.expect(initial.compaction_trigger_tokens == null);
            try std.testing.expect(!next.auto_compaction);
            try std.testing.expectEqual(@as(?usize, 64_000), next.compaction_trigger_tokens);
        }

        test "host computer config and advertisement follow enabled root projection without pairing" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            for ([_]bool{ false, true }) |enabled| {
                state.computer_use = enabled;
                for ([_]bool{ false, true }) |denied| {
                    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop"), .pattern = @constCast("*"), .action = .deny }};
                    var tools = try state.cfg.mode_registry.buildModelToolProjection(alloc, builtins.advertisement_set, "normal", .{
                        .computer_use = enabled,
                        .permission_rules = if (denied) .{ .rules = &rules } else .{},
                    });
                    defer tools.deinit(alloc);
                    const config = Engine.buildConfig(&state, &state.active_session.?, .{
                        .advertised_tool_names = tools.advertised_names,
                        .advertised_functions = tools.advertised_functions,
                        .custom_tool_guidance = tools.custom_guidance,
                    }, false);
                    try std.testing.expectEqual(enabled and !denied, config.computer_use);
                    try std.testing.expectEqual(enabled and !denied, projection.computerUseAvailable(tools.advertised_names));
                }
            }
        }

        test "host prepared mutation dependency retains configured permission denial" {
            const alloc = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const workspace = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
            defer alloc.free(workspace);
            var state = try Engine.initState(alloc, workspace, .ask);
            defer state.deinit();
            state.permission_rules = try permissions.ownedRuleSet(alloc, "edit", "blocked.txt", .deny);
            state.active_session.?.permission_rules = state.permission_rules;
            var ctx = context(&state);
            const deps = Engine.dependencies(&ctx);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const call: types.ToolCall = .{ .id = "prepared", .name = "write_file", .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}" };
            var prepared = switch (try admission.prepareFileMutationCall(arena.allocator(), call, .{ .tool_registry = builtins.registry, .workspace_root = workspace })) {
                .prepared => |value| value,
                else => return error.TestExpectedPreparedMutation,
            };
            defer prepared.deinit(arena.allocator());
            const outcome = try deps.request_prepared_file_mutation_permission.?(deps.ctx, arena.allocator(), call, &prepared, .{
                .model = "test-model",
                .pending_assistant = .{ .role = .assistant, .tool_calls = &.{call} },
                .target_call_id = call.id,
                .origin = .root,
            }, .ask, &.{}, null, &.{});
            try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, outcome.decision);
            try std.testing.expect(outcome.execution_authority == null);
        }

        test "host activity bounds large multiline command labels" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            var ctx = context(&state);
            const deps = Engine.dependencies(&ctx);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const label = try deps.describe_tool_action(deps.ctx, arena.allocator(), .{
                .id = "large",
                .name = "shell",
                .arguments_json = "{\"action\":\"run\",\"command\":\"" ++ ("x\\n" ** 20_000) ++ "\"}",
            }, null, &.{});
            try std.testing.expect(label.len <= 180);
            try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
            try std.testing.expect(std.mem.find(u8, label, "...") != null);
        }

        test "host credential publication adopts rotation without exposing secret output" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.provider = support.fakeProviderId();
            state.active_session.?.provider = state.provider;
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var ctx = context(&state);
            const deps = Engine.dependencies(&ctx);
            try deps.push_event(deps.ctx, .{ .credential_refreshed = .{ .token = try std.heap.c_allocator.dupe(u8, "fresh-token"), .source = .configured } });
            try std.testing.expectEqualStrings("fresh-token", state.api_key);
            try std.testing.expectEqualStrings("fresh-token", state.active_session.?.api_key);
            try std.testing.expectEqualDeep(support.fakeProviderId(), state.provider);
            try std.testing.expectEqualDeep(support.fakeProviderId(), state.active_session.?.provider);
            try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
        }

        test "host command output publishes once and drops cancelled suffix without changing retained chunks" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var ctx = context(&state);
            const tool = Engine.toolContext(&ctx);
            const id: types.ToolLifecycleId = .{ .turn_id = 42, .call_id = "command" };
            try tool.on_output_chunk(tool.output_chunk_ctx, id, .stdout, "visible-one");
            try tool.on_output_chunk(tool.output_chunk_ctx, id, .stderr, "visible-two");
            capture.fail = true;
            try std.testing.expectError(error.TestPublicationFailure, tool.on_output_chunk(tool.output_chunk_ctx, id, .stdout, "rejected"));
            capture.fail = false;
            state.active_session.?.cancel_flag.store(true, .release);
            try tool.on_output_chunk(tool.output_chunk_ctx, id, .stdout, "late-one");
            try tool.on_output_chunk(tool.output_chunk_ctx, id, .stderr, "late-two");
            try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
            try std.testing.expectEqualStrings("visible-one", capture.events.items[0].command_output.text);
            try std.testing.expectEqualStrings("visible-two", capture.events.items[1].command_output.text);
            try std.testing.expectEqual(@as(u64, 42), capture.events.items[0].command_output.lifecycle_id.?.turn_id);
            try std.testing.expectEqual(.stdout, capture.events.items[0].command_output.stream);
            try std.testing.expectEqual(.stderr, capture.events.items[1].command_output.stream);
        }

        test "host HTTP publication owns semantic nested catalogs for every connection locale" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var ctx = context(&state);
            const deps = Engine.dependencies(&ctx);
            _ = try deps.push_http_error(deps.ctx, alloc, .unauthorized, "", .configured, null);
            const status = capture.events.items[0].api_status_text;
            try std.testing.expect(status == .concat);
            const messages = @import("../../i18n/messages/app_runtime.zig");
            inline for (.{ .en, .zh, .ja }) |locale| {
                const rendered = try status.render(alloc, locale);
                defer alloc.free(rendered);
                try std.testing.expect(std.mem.find(u8, rendered, messages.text(locale, .auth_source_configured)) != null);
                try std.testing.expect(std.mem.find(u8, rendered, messages.text(locale, .check_provider_api_key)) != null);
                try std.testing.expect(std.mem.find(u8, rendered, "HTTP 401") != null);
            }
            _ = try deps.push_http_error(deps.ctx, alloc, .bad_gateway, "{\"error\":{\"provider\":\"Cancelled\",\"message\":\"provider-external-detail\"}}", null, null);
            const chinese = try capture.events.items[1].api_status_text.render(alloc, .zh);
            defer alloc.free(chinese);
            try std.testing.expect(std.mem.find(u8, chinese, messages.text(.zh, .api_request_failed)) != null);
            try std.testing.expect(std.mem.find(u8, chinese, "Cancelled") != null);
            try std.testing.expect(std.mem.find(u8, chinese, "provider-external-detail") != null);
        }

        test "host committed file handoff retains tracker preimage and terminal publishes canonical diff" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            var tracker: @import("../../workspace/change_tracker.zig").ChangeTracker = .{};
            defer tracker.deinit(std.heap.c_allocator);
            state.change_tracker = &tracker;
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var ctx = context(&state);
            defer Engine.deinitContext(&ctx);
            const deps = Engine.dependencies(&ctx);
            const source = handoff();
            const report = deps.publish_committed_file_handoff(deps.ctx, source);
            try std.testing.expectEqual(.skipped, report.diff);
            try std.testing.expectEqual(.published, report.tracker);
            try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
            try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
                .id = .{ .turn_id = 42, .call_id = "committed" },
                .presentation_group_id = .{ .turn_id = 42, .anchor_step_id = 1 },
                .reconciles_provisional_call_id = null,
                .tool_name = "write_file",
                .activity_kind = .write,
                .arguments_json = "{\"path\":\"tracked.txt\"}",
            } });
            const terminal = committedTerminal();
            try deps.push_tool_lifecycle(deps.ctx, terminal);
            const retained = capture.events.items[1].tool_lifecycle.terminal.result_memory.?.committed_file_presentation.?;
            try std.testing.expectEqualStrings("before\n", retained.previous_content.?);
            try std.testing.expectEqualStrings("after\n", retained.after_content.?);
            try std.testing.expect(retained.after_content.?.ptr != terminal.terminal.result_memory.?.committed_file_presentation.?.after_content.?.ptr);
            var model = transcript.TranscriptModel.init(alloc);
            defer model.deinit();
            // Lifecycle events are scoped to the root turn that published them.
            try model.apply(.{ .begin_prompt = .{ .text = @constCast("write file"), .root_turn_id = 42 } });
            for (capture.events.items) |event| try model.apply(event);
            var diff_count: usize = 0;
            for (model.blocks.items) |block| if (block.kind == .diff) {
                diff_count += 1;
                try std.testing.expectEqual(@as(?usize, 1), block.additions);
                try std.testing.expectEqual(@as(?usize, 1), block.deletions);
                try std.testing.expect(std.mem.find(u8, block.patch.?, "after") != null);
            };
            try std.testing.expectEqual(@as(usize, 1), diff_count);
            var snapshot = try tracker.snapshot(alloc);
            defer snapshot.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 1), snapshot.operations.len);
            try std.testing.expectEqualStrings(source.tracker.raw_path, snapshot.operations[0].path);
            try std.testing.expect(snapshot.operations[0].path.ptr != source.tracker.raw_path.ptr);
            try std.testing.expectEqualStrings(source.tracker.previous_content.?, snapshot.operations[0].previous_content.?);
            try std.testing.expect(snapshot.operations[0].previous_content.?.ptr != source.tracker.previous_content.?.ptr);
        }

        test "host terminal diff publication failure does not lose committed tracker state" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            var tracker: @import("../../workspace/change_tracker.zig").ChangeTracker = .{};
            defer tracker.deinit(std.heap.c_allocator);
            state.change_tracker = &tracker;
            var capture: Capture = .{ .fail = true };
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var ctx = context(&state);
            defer Engine.deinitContext(&ctx);
            const deps = Engine.dependencies(&ctx);
            const report = deps.publish_committed_file_handoff(deps.ctx, handoff());
            try std.testing.expectEqual(.skipped, report.diff);
            try std.testing.expectEqual(.published, report.tracker);
            try std.testing.expectError(error.TestPublicationFailure, deps.push_tool_lifecycle(deps.ctx, committedTerminal()));
            try std.testing.expectEqual(@as(usize, 1), tracker.operationCount());
            try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
        }

        test "host prepared diff retains compact elisions and complete approved review" {
            const alloc = std.testing.allocator;
            var after: std.ArrayList(u8) = .empty;
            defer after.deinit(alloc);
            for (1..121) |number| {
                var line: [32]u8 = undefined;
                try after.appendSlice(alloc, try std.fmt.bufPrint(&line, "full-review-{d:0>3}\n", .{number}));
            }
            var source = handoff();
            const lines = [_]diff.PreviewLine{
                .{ .op = .addition, .new_line = 1, .text = "full-review-001" },
                .{ .op = .elision, .text = "⋯ +118 omitted" },
                .{ .op = .addition, .new_line = 120, .text = "full-review-120" },
            };
            source.preview = .{ .path = "full-review.txt", .lines = &lines, .additions = 120, .deletions = 0, .truncated = true };
            source.tracker.previous_content = null;
            source.full_view.?.after_content = after.items;
            const payload = try formatDiff(alloc, alloc, source);
            defer diff.freeDiffEntryPayload(alloc, payload);
            try std.testing.expect(std.mem.find(u8, payload.preview, "⋯ +118 omitted") != null);
            try std.testing.expect(std.mem.find(u8, payload.full.?.content, "full-review-001") != null);
            try std.testing.expect(std.mem.find(u8, payload.full.?.content, "full-review-120") != null);
            try std.testing.expect(std.mem.find(u8, payload.full.?.content, "⋯ +118 omitted") == null);
        }

        test "host prepared diff retains compact output when full formatting allocation fails" {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
            const payload = try formatDiff(std.testing.allocator, failing.allocator(), handoff());
            defer diff.freeDiffEntryPayload(std.testing.allocator, payload);
            try std.testing.expect(payload.full == null);
            try std.testing.expect(std.mem.find(u8, payload.preview, "after") != null);
        }

        test "host full diff keeps unchanged review elisions" {
            const before = "same-01\nsame-02\nsame-03\nsame-04\nsame-05\nsame-06\nsame-07\nsame-08\nsame-09\nsame-10\nold\n";
            const after = "same-01\nsame-02\nsame-03\nsame-04\nsame-05\nsame-06\nsame-07\nsame-08\nsame-09\nsame-10\nnew\n";
            const full = (try diff.formatFileChangeFullDiff(std.testing.allocator, before, .{ .after_content = after, .lifecycle_id = .{ .turn_id = 41, .call_id = "context-elision" } }, .{})).?;
            defer full.deinit(std.testing.allocator);
            try std.testing.expect(std.mem.find(u8, full.content, "5 unchanged lines ⋯") != null);
            try std.testing.expect(std.mem.find(u8, full.content, "old") != null);
            try std.testing.expect(std.mem.find(u8, full.content, "new") != null);
        }

        test "host source-only prompt preserves table code and rule Markdown through transcript ownership" {
            if (comptime @import("../../hosts/target.zig").is_wasm) return;
            const alloc = std.testing.allocator;
            var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            const markdown = "Before table.\n| Name | Count |\n|------|------:|\n| api | 7 |\nAfter table.\n\n```zig\nconst ready = true;\n```\n\n---\n";
            var gateway = support.FakeGateway.init(alloc, &.{.{ .content = markdown }});
            defer gateway.deinit();
            var state = try Engine.initState(alloc, home.root, .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            state.cfg.auth_mode = .host_managed;
            state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
            state.context_enabled = false;
            state.active_session.?.provider = support.fakeProviderId();
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var message: jsonrpc.Message = .{ .id = .{ .integer = 7 }, .method = "session/prompt", .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Describe\"}]}" };
            _ = try Engine.handlePrompt(&state, alloc, &message, "normal", .ask, null, null, null);
            var model = transcript.TranscriptModel.init(alloc);
            defer model.deinit();
            for (capture.events.items) |event| try model.apply(event);
            const snapshot = try std.json.Stringify.valueAlloc(alloc, model.blocks.items, .{});
            defer alloc.free(snapshot);
            const table_at = std.mem.find(u8, snapshot, "| api | 7 |") orelse return error.TestExpectedTable;
            const code_at = std.mem.find(u8, snapshot, "const ready = true;") orelse return error.TestExpectedCode;
            const rule_at = std.mem.find(u8, snapshot, "\\n---\\n") orelse return error.TestExpectedRule;
            try std.testing.expect(table_at < code_at and code_at < rule_at);
            try std.testing.expect(std.mem.findScalar(u8, snapshot, 0x1b) == null);
            try std.testing.expectEqualStrings(markdown, state.active_session.?.session_rt.agent.history.items[0].assistant.assistant);
        }

        test "host root and copied child review contexts retain in-flight bytes and follow live selection" {
            const providers = @import("../../providers/provider_set.zig");
            const classifier = @import("../../permissions/auto_classifier.zig");
            const Review = struct {
                source: *providers.ReviewModel,
                expected: []const u8,
                default_model: ?[]const u8 = "provider-reviewer",
                change: bool = false,
                calls: usize = 0,
                fn review(raw: ?*anyopaque, _: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
                    const self: *@This() = @ptrCast(@alignCast(raw.?));
                    self.calls += 1;
                    try std.testing.expectEqualStrings(self.expected, input.reviewModel(self.default_model, request.review_turn.model));
                    try std.testing.expectEqualStrings("test-api-key", input.credential);
                    try std.testing.expect(input.usage != null);
                    if (self.change) {
                        self.source.set("next-reviewer", .{});
                        try std.testing.expectEqualStrings(self.expected, input.reviewer_model);
                    }
                    return .evidence_incomplete;
                }
            };
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.review_model.set("first-reviewer", .{});
            var root_review: Review = .{ .source = &state.review_model, .expected = "first-reviewer", .change = true };
            var child_review: Review = .{ .source = &state.review_model, .expected = "next-reviewer", .default_model = "child-reviewer" };
            var ctx = context(&state);
            var root = Engine.toolContext(&ctx);
            root.permission_reviewer_provider = .{ .context = &root_review, .review_fn = Review.review };
            var child = root;
            child.permission_reviewer_provider = .{ .context = &child_review, .review_fn = Review.review };
            try std.testing.expect(root.review_model.? == &state.review_model);
            try std.testing.expect(child.review_model.? == &state.review_model);
            const root_classifier = root.admissionInput().auto_classifier;
            const child_classifier = child.admissionInput().auto_classifier;
            var request: classifier.ReviewRequest = .{
                .review_turn = .{ .model = "conversation-model", .pending_assistant = .{ .role = .assistant }, .target_call_id = "call", .origin = .root },
                .targets = &.{},
                .action = .{ .tool = .{ .tool_name = "test", .arguments_json = "{}" } },
            };
            try std.testing.expect((try root_classifier.review(alloc, request)) == .evidence_incomplete);
            root_review.change = false;
            request.review_turn.origin = .subagent;
            try std.testing.expect((try child_classifier.review(alloc, request)) == .evidence_incomplete);
            state.review_model.set("openai/gpt-5-reviewer", state.cfg.provider_set);
            root_review.expected = "openai/gpt-5-reviewer";
            child_review.expected = "openai/gpt-5-reviewer";
            try std.testing.expect((try root_classifier.review(alloc, request)) == .evidence_incomplete);
            try std.testing.expect((try child_classifier.review(alloc, request)) == .evidence_incomplete);
            state.review_model.set(null, state.cfg.provider_set);
            root_review.expected = "provider-reviewer";
            child_review.expected = "child-reviewer";
            try std.testing.expect((try root_classifier.review(alloc, request)) == .evidence_incomplete);
            try std.testing.expect((try child_classifier.review(alloc, request)) == .evidence_incomplete);
            child_review.default_model = null;
            child_review.expected = "conversation-model";
            try std.testing.expect((try child_classifier.review(alloc, request)) == .evidence_incomplete);
            try std.testing.expectEqual(@as(usize, 3), root_review.calls);
            try std.testing.expectEqual(@as(usize, 4), child_review.calls);
            try std.testing.expectEqualStrings("test-model", state.active_session.?.model);
        }

        test "host MCP changes use reminders without replacing the pinned static prefix" {
            const alloc = std.testing.allocator;
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            const mcp_mod = @import("../../mcp/mcp_runtime.zig");
            const mcp = try alloc.create(mcp_mod.McpRuntime);
            mcp.* = mcp_mod.McpRuntime.init(alloc);
            state.active_session.?.mcp = mcp;
            try mcp.addServer(.{ .name = try alloc.dupe(u8, "linear"), .transport = .http, .url = try alloc.dupe(u8, "https://example.invalid/mcp"), .enabled = false });
            mcp.discovery_state.store(.complete, .release);
            mcp.servers.items[0].state.store(.disabled, .release);
            var ctx = context(&state);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var first: std.ArrayList(types.ChatMessage) = .empty;
            try Engine.appendStatic(&ctx, arena.allocator(), "project context", &first);
            _ = try state.active_session.?.session_rt.agent.pinStablePrefix(alloc, "local", "test-model", first.items);
            mcp.servers.items[0].config.enabled = true;
            mcp.servers.items[0].state.store(.ready, .release);
            var second: std.ArrayList(types.ChatMessage) = .empty;
            try Engine.appendStatic(&ctx, arena.allocator(), "project context", &second);
            var drained: std.ArrayList(types.ChatMessage) = .empty;
            try std.testing.expectEqual(@as(usize, 1), try state.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            try std.testing.expectEqual(types.HostReminderKind.mcp, drained.items[0].host_reminder.?.kind);
            try std.testing.expect(std.mem.find(u8, drained.items[0].content.?, "linear: disabled -> ready") != null);
            const pinned = try state.active_session.?.session_rt.agent.pinStablePrefix(alloc, "local", "test-model", second.items);
            for (first.items, pinned) |a, b| try std.testing.expectEqualStrings(a.content.?, b.content.?);
        }

        test "host static MCP reminders target foreground or existing idle context never background or fresh context" {
            const alloc = std.testing.allocator;
            const catalog = @import("../../mcp/model_catalog.zig");
            var state = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer state.deinit();
            var foreground = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer foreground.deinit();
            var other = try Engine.initState(alloc, "/tmp/workspace", .ask);
            defer other.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            const prefix = [_]types.ChatMessage{.{ .role = .system, .content = "pinned" }};
            _ = try foreground.active_session.?.session_rt.agent.pinStablePrefix(alloc, "local", "test-model", &prefix);
            _ = try other.active_session.?.session_rt.agent.pinStablePrefix(alloc, "local", "test-model", &prefix);
            var ctx = context(&state);
            ctx.session_override = &foreground.active_session.?;
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var messages: std.ArrayList(types.ChatMessage) = .empty;
            var drained: std.ArrayList(types.ChatMessage) = .empty;
            const previous = [_]catalog.ServerSummary{.{ .name = @constCast("linear"), .availability = .ready, .tool_count = 74 }};
            try std.testing.expect((try state.mcp_catalog_baseline.observe(alloc, alloc, &previous)) == null);
            try Engine.appendStatic(&ctx, arena.allocator(), "project context", &messages);
            try std.testing.expectEqual(@as(usize, 1), try foreground.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            try std.testing.expectEqual(types.HostReminderKind.mcp, drained.items[0].host_reminder.?.kind);
            try std.testing.expectEqual(@as(usize, 0), try state.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            try std.testing.expectEqual(@as(usize, 0), try other.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            ctx.session_override = null;
            _ = try state.active_session.?.session_rt.agent.pinStablePrefix(alloc, "local", "test-model", &prefix);
            state.mcp_catalog_baseline.deinit(alloc);
            try std.testing.expect((try state.mcp_catalog_baseline.observe(alloc, alloc, &previous)) == null);
            try Engine.appendStatic(&ctx, arena.allocator(), "project context", &messages);
            drained.clearRetainingCapacity();
            try std.testing.expectEqual(@as(usize, 1), try state.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            try std.testing.expectEqual(@as(usize, 0), try foreground.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            try std.testing.expectEqual(@as(usize, 0), try other.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
            state.active_session.?.session_rt.agent.clearHistory(alloc);
            state.mcp_catalog_baseline.deinit(alloc);
            try std.testing.expect((try state.mcp_catalog_baseline.observe(alloc, alloc, &previous)) == null);
            try Engine.appendStatic(&ctx, arena.allocator(), "project context", &messages);
            try std.testing.expectEqual(@as(usize, 0), try state.active_session.?.session_rt.agent.drainHostReminders(arena.allocator(), &drained));
        }

        test "host canceled admitted prompt never calls provider and publishes interrupted terminal history" {
            if (comptime @import("../../hosts/target.zig").is_wasm) return;
            const alloc = std.testing.allocator;
            var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            var gateway = support.FakeGateway.init(alloc, &.{});
            defer gateway.deinit();
            var state = try Engine.initState(alloc, home.root, .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            state.cfg.auth_mode = .host_managed;
            state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
            state.context_enabled = false;
            state.active_session.?.provider = support.fakeProviderId();
            state.active_session.?.cancel_flag.store(true, .release);
            var capture: Capture = .{};
            defer capture.deinit();
            state.output_context = &capture;
            state.output_event_fn = Capture.deliver;
            var message: jsonrpc.Message = .{ .id = .{ .integer = 7 }, .method = "session/prompt", .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"cancel me\"}]}" };
            const outcome = try Engine.handlePrompt(&state, alloc, &message, "normal", .ask, null, null, null);
            try std.testing.expectEqual(@import("types.zig").StopReason.cancelled, outcome.stop_reason);
            try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
            var terminal: ?usize = null;
            var finished: ?usize = null;
            for (capture.events.items, 0..) |event, index| switch (event) {
                .tool_lifecycle => |event_value| if (event_value == .turn_finished) {
                    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, event_value.turn_finished.outcome);
                    terminal = index;
                },
                .finish_prompt => |event_value| {
                    try std.testing.expect(event_value.turn == .interrupted);
                    finished = index;
                },
                else => {},
            };
            try std.testing.expect(terminal.? < finished.?);
            try std.testing.expect(state.active_session.?.session_rt.agent.history.items[0] == .interrupted);
        }

        test "host manual compaction commits one checkpoint with no continuation or tool advertisement" {
            try @import("test_tier").requireSlow();
            const stream = @import("../../agent/stream_provider.zig");
            const Probe = struct {
                fn observe(request: stream.ModelRequest) !void {
                    try std.testing.expectEqualStrings("test-model", request.model);
                    try std.testing.expectEqualStrings("session_1", request.trace_ctx.session_id orelse return error.MissingCompactionSessionContext);
                    try std.testing.expect(!std.mem.allEqual(u8, &request.trace_ctx.trace_id, 0));
                    try std.testing.expect(!std.mem.allEqual(u8, &request.trace_ctx.span_id, 0));
                    try std.testing.expectEqual(@as(u64, 0), request.trace_ctx.turn_id);
                    try std.testing.expectEqual(@as(u64, 0), request.trace_ctx.step_id);
                    try std.testing.expectEqual(@as(u64, 0), request.trace_ctx.subagent_id);
                    try std.testing.expectEqual(@as(usize, 0), request.tools.advertised_names.len);
                    try std.testing.expectEqual(@as(usize, 0), request.tools.advertised_functions.len);
                    try std.testing.expectEqual(@as(usize, 0), request.tools.additional_functions.len);
                    try std.testing.expectEqual(@as(usize, 0), request.tools.selected_dynamic.len);
                    try std.testing.expect(request.tool_choice == .none);
                }
                // Unknown windows cap the request at twice the source target,
                // below this host's fixed request; a known window plans normally.
                fn capabilities(_: []const u8) @import("../../config/model_capabilities.zig").Capabilities {
                    return .{ .context_window = 40_000 };
                }
            };
            const alloc = std.testing.allocator;
            var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Continue after manual compaction with the user's constraints intact." }});
            defer gateway.deinit();
            gateway.observe_request = Probe.observe;
            var state = try Engine.initState(alloc, home.root, .ask);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            state.cfg.auth_mode = .host_managed;
            state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = Probe.capabilities };
            state.active_session.?.provider = support.fakeProviderId();
            state.auto_compaction = false;
            state.compaction_trigger_k = 10_000;
            const history = [_]types.HistoryTurn{
                .{ .assistant = .{ .user = .{ .text = @constCast("exact user request") }, .assistant = @constCast("exact completed response\n" ++ ("evidence " ** 1000)) } },
                .{ .assistant = .{ .user = .{ .text = @constCast("second user request") }, .assistant = @constCast("second response") } },
            };
            const active = &state.active_session.?;
            active.store = try @import("../../session/session_store.zig").Store.initFromHome(alloc, home.home, home.root);
            active.writable = try active.store.?.startWritableSession(alloc, .{
                .id = @constCast("session_1"),
                .origin_workspace_root = @constCast(home.root),
                .workspace_root = @constCast(home.root),
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = .literal("en"),
                .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
                .history = @constCast(&history),
                .total_input_tokens = 0,
                .total_output_tokens = 0,
            });
            for (history) |turn| try active.session_rt.appendHistoryEntry(alloc, turn);
            try Engine.compact(&state);
            try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
            try std.testing.expect(!active.writable.?.conversation_writer.turn_open);
            try std.testing.expect(active.writable.?.state.recovery_checkpoint == null);
            try std.testing.expect(active.session_rt.agent.history.items[0] == .compacted_summary);
            // History pages omit checkpoint records; the full durable state keeps them.
            var durable = try active.store.?.loadReadOnly(alloc, "session_1");
            defer durable.deinit(alloc);
            try std.testing.expect(durable.history[durable.context_history_start] == .compacted_summary);
            for (durable.history) |turn| try std.testing.expect(turn != .interrupted);
            const completed_activity = state.worker.compactionActivitySnapshot();
            try std.testing.expectEqual(@import("../../output/compaction_activity.zig").Outcome.succeeded, completed_activity.operation.?.phase.terminal.outcome);
            state.worker.finishProcessing();
            try std.testing.expectEqualDeep(completed_activity, state.worker.compactionActivitySnapshot());
            state.host_instructions = try alloc.dupe(u8, "fixed tool guidance " ** 20_000);
            try std.testing.expectError(error.ContextCapacityExceeded, Engine.compact(&state));
            const failed_activity = state.worker.compactionActivitySnapshot();
            try std.testing.expect(failed_activity.operation.?.id != completed_activity.operation.?.id);
            try std.testing.expectEqual(error.ContextCapacityExceeded, failed_activity.operation.?.phase.terminal.err.?);
            try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        }

        test "host transient context reloads distinct finite life children and durable cancelled outcomes" {
            try @import("test_tier").requireSlow();
            const child_state = @import("../../subagent/child_state.zig");
            const authority = @import("../../subagent/authority.zig");
            const child_host = @import("../../subagent/tool_host.zig");
            const Fixture = struct {
                fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
                    return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
                }
            };
            const alloc = std.testing.allocator;
            var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            var state = try Engine.initState(alloc, home.root, .ask);
            defer state.deinit();
            state.cfg.context_registry = .{ .default_provider = @import("../../../builtins/context.zig").provider };
            const active = &state.active_session.?;
            active.store = try @import("../../session/session_store.zig").Store.initFromHome(alloc, home.home, home.root);
            active.writable = try active.store.?.startWritableSession(alloc, .{
                .id = @constCast("session_1"),
                .origin_workspace_root = @constCast(home.root),
                .workspace_root = @constCast(home.root),
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = .literal("en"),
                .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
            });
            state.dispatch_subagent_host = try child_host.Runtime.create(alloc, &active.store.?, "session_1", .{ .resolve_fn = Fixture.resolve }, .{});
            var registry = try child_state.Registry.init(alloc, "session_1");
            defer registry.deinit(alloc);
            const names = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo", "alpha-next", "bravo-next" };
            const ids = [_][]const u8{ "child-alpha", "child-bravo", "child-charlie", "child-delta", "child-echo", "child-alpha-next", "child-bravo-next" };
            for (names, ids, 0..) |name, id, index| {
                try registry.appendPersistent(alloc, id, name, "private child instructions", .{ .id = @constCast(name), .message = @constCast("private child task"), .created_at_ms = 1 });
                if (index < 2) try registry.finish(alloc, 0, id, name, .completed, null);
            }
            {
                const store = state.dispatch_subagent_host.?.managed.state_store;
                var lock = try store.acquireLock(alloc);
                defer lock.release();
                try store.save(alloc, registry);
            }
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var ctx = context(&state);
            var messages: std.ArrayList(types.ChatMessage) = .empty;
            try Engine.appendRuntime(&ctx, arena.allocator(), &messages);
            const running = messages.items[messages.items.len - 1].content.?;
            try std.testing.expect(std.mem.find(u8, running, "distinct_children: 7\n") != null);
            try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, running, "  phase: running\n"));
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, running, "  phase: finished\n  last_outcome: completed\n"));
            try std.testing.expect(std.mem.find(u8, running, "private child") == null);
            for (registry.children) |child| if (child.active) |work| try registry.finish(alloc, work.root_turn_id, child.id, work.id, .cancelled, null);
            {
                const store = state.dispatch_subagent_host.?.managed.state_store;
                var lock = try store.acquireLock(alloc);
                defer lock.release();
                try store.save(alloc, registry);
            }
            messages.clearRetainingCapacity();
            try Engine.appendRuntime(&ctx, arena.allocator(), &messages);
            const cancelled = messages.items[messages.items.len - 1].content.?;
            try std.testing.expect(std.mem.find(u8, cancelled, "distinct_children: 7\n") != null);
            try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, cancelled, "  phase: finished\n  last_outcome: cancelled\n"));
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, cancelled, "  phase: finished\n  last_outcome: completed\n"));
            try std.testing.expect(std.mem.find(u8, cancelled, "  phase: running\n") == null);
            for (names, ids) |name, id| try std.testing.expect(std.mem.find(u8, cancelled, try std.fmt.allocPrint(arena.allocator(), "- id: {s}\n  name: {s}\n", .{ id, name })) != null);
            state.dispatch_subagent_host.?.deinit();
            state.dispatch_subagent_host = null;
            state.dispatch_subagent_host = try child_host.Runtime.create(alloc, &active.store.?, "session_1", .{ .resolve_fn = Fixture.resolve }, .{});
            messages.clearRetainingCapacity();
            try Engine.appendRuntime(&ctx, arena.allocator(), &messages);
            try std.testing.expectEqualStrings(cancelled, messages.items[messages.items.len - 1].content.?);
        }

        test "host child execution projects admitted rules despite replaced live root policy" {
            try @import("test_tier").requireSlow();
            const authority = @import("../../subagent/authority.zig");
            const child_host = @import("../../subagent/tool_host.zig");
            const child_execution = @import("../../subagent/execution.zig");
            const domain = @import("../../subagent/domain.zig");
            const model_contract = @import("../../subagent/model_contract.zig");
            const Fixture = struct {
                fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
                    const rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
                    return authority.HostAuthority.capture(alloc, &.{ "shell", "read_file" }, &.{}, .{ .rules = @constCast(&rules) }, &.{});
                }
                fn child(raw: ?*anyopaque, turn: *child_execution.TurnContext, message: domain.QueuedMessage, captured: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) child_execution.ServiceError!child_execution.RunOutcome {
                    const state: *runtime.ServerState = @ptrCast(@alignCast(raw.?));
                    std.testing.expectEqual(types.PermissionAction.allow, state.permission_rules.rules[0].action) catch return error.ProviderFailed;
                    std.testing.expectEqual(types.PermissionAction.deny, captured.rules.rules[0].action) catch return error.ProviderFailed;
                    return Engine.runChild(raw, turn, message, captured, cancel);
                }
                fn observe(request: @import("../../agent/stream_provider.zig").ModelRequest) !void {
                    for (request.tools.advertised_names) |name| try std.testing.expect(!std.mem.eql(u8, name, "read_file"));
                    try std.testing.expectEqual(@import("../../config/model_capabilities.zig").Computer.none, request.tools.computer);
                }
            };
            const alloc = std.testing.allocator;
            var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Child finished." }});
            defer gateway.deinit();
            gateway.observe_request = Fixture.observe;
            var state = try Engine.initState(alloc, home.root, .full_access);
            defer state.deinit();
            state.writer = jsonrpc.Writer.initCallback(null, discardRpc);
            state.cfg.auth_mode = .host_managed;
            state.cfg.context_registry = .{ .default_provider = @import("../../workspace/context_contract.zig").empty_provider };
            state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
            state.context_enabled = false;
            state.permission_rules = try permissions.ownedRuleSet(alloc, "read", "*", .allow);
            state.active_session.?.permission_rules = state.permission_rules;
            state.active_session.?.provider = support.fakeProviderId();
            state.active_session.?.credential_source = .host_managed;
            const active = &state.active_session.?;
            active.store = try @import("../../session/session_store.zig").Store.initFromHome(alloc, home.home, home.root);
            active.writable = try active.store.?.startWritableSession(alloc, .{
                .id = @constCast("session_1"),
                .origin_workspace_root = @constCast(home.root),
                .workspace_root = @constCast(home.root),
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = .literal("en"),
                .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
            });
            state.dispatch_subagent_host = try child_host.Runtime.create(alloc, &active.store.?, "session_1", .{ .resolve_fn = Fixture.resolve }, .{ .context = &state, .run_fn = Fixture.child });
            var request = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "Inspect the workspace" } });
            defer request.deinit(alloc);
            const options: child_host.ExecuteOptions = .{
                .caller_id = "session_1",
                .root_turn_id = 42,
                .invocation_id = "immutable-child",
                .parent_permission_mode = .auto,
                .defaults = .{ .provider = support.fakeProviderId(), .model = "test-model", .effort = .auto, .conversation_language = .literal("en") },
                .max_result_bytes = 4096,
                .timestamp_ms = 1,
            };
            const started = try state.dispatch_subagent_host.?.executeManaged(alloc, &request, options);
            defer alloc.free(started.body);
            try std.testing.expect(started.success);
            var wait: model_contract.Request = .{ .wait = .{} };
            const settled = try state.dispatch_subagent_host.?.executeManaged(alloc, &wait, options);
            defer alloc.free(settled.body);
            try std.testing.expect(settled.success);
            try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        }
    };
}
