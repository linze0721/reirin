const std = @import("std");
const test_tier = @import("test_tier");
const support = @import("support.zig");
const types = @import("../../../shared/types.zig");
const code_action = @import("../code_action.zig");
const Language = @import("../../../config/code_language.zig").Language;
const builtin_tools = @import("../../../../builtins/tools.zig");
const io_mod = @import("../../../shared/io.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const web_search_contract = @import("../../../tooling/web_search_contract.zig");
const tool_contracts = @import("../tool_contracts.zig");
const session_codec = @import("../../../session/session_codec.zig");
const Config = @import("../config.zig").Config;

fn expect_no_native_children(body: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, body, "\"tool_calls\":") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_call_id\":") == null);
}

test "RLM helpers issue ordered batches and preserve match and failure identities" {
    try test_tier.requireSlow();
    const ask_model = @import("../ask_model_executor.zig");
    const stream_provider = @import("../../stream_provider.zig");
    const Fake = struct {
        fn stream(_: ?*anyopaque, alloc: std.mem.Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            try request.admission.admit();
            const args = try std.json.parseFromSlice(std.json.Value, alloc, request.messages[0].content.?, .{});
            defer args.deinit();
            const input = args.value.object.get("input").?.string;
            const prompt = args.value.object.get("prompt").?.string;
            if (std.mem.eql(u8, input, "unavailable")) return error.FakeProviderFailure;
            const schema = request.response_format.?.schema;
            const content = if (std.mem.eql(u8, prompt, "Find leads")) content: {
                try std.testing.expectEqualStrings("object", schema.object.get("type").?.string);
                break :content if (std.mem.eql(u8, input, "skip"))
                    "{\"match\":false,\"reason\":\"negative\"}"
                else
                    "{\"match\":true,\"reason\":\"evidence\"}";
            } else content: {
                try std.testing.expectEqualStrings("Extract data", prompt);
                try std.testing.expectEqualStrings("null", schema.object.get("type").?.array.items[1].string);
                break :content if (std.mem.eql(u8, input, "skip")) "null" else "\"found\"";
            };
            return .{ .completed = .{ .completion = .{ .content = content } } };
        }
    };
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source =
        \\const items = ["find", {id:"skip-id", text:"skip"}, {id:"fail-id", text:"unavailable"}, "end"];
        \\const filter = llm.filter(items, "Find leads");
        \\if (!(filter instanceof Promise)) throw new Error("expected Promise");
        \\const leads = await filter;
        \\const map = llm.map(items, "Extract data", {type:["string", "null"]});
        \\if (!(map instanceof Promise)) throw new Error("expected Promise");
        \\return [leads, await map, await llm.filter([], "Find leads"), await llm.map([], "Extract data", {})];
        },
        .{ .language = .lua, .source =
        \\local items = {"find", {id="skip-id", text="skip"}, {id="fail-id", text="unavailable"}, "end"}
        \\local leads = llm.filter(items, "Find leads")
        \\return {leads, llm.map(items, "Extract data", {type={"string", "null"}}), llm.filter({}, "Find leads"), llm.map({}, "Extract data", {})}
        },
        .{ .language = .python, .source =
        \\items = ["find", {"id":"skip-id", "text":"skip"}, {"id":"fail-id", "text":"unavailable"}, "end"]
        \\leads = llm.filter(items, "Find leads")
        \\return [leads, llm.map(items, "Extract data", {"type":["string", "null"]}), llm.filter([], "Find leads"), llm.map([], "Extract data", {})]
        },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        const alloc = std.testing.allocator;
        var kernel = try code_action.Kernel.init(case.language, alloc, null);
        defer kernel.deinit();
        var driver = try code_action.Driver.init(alloc, 1, case.source, &kernel, .{});
        for (0..2) |_| {
            const step = kernel.poll();
            if (step == .failed) std.debug.print("{s}: {s}\n", .{ @tagName(case.language), step.failed.message });
            try std.testing.expect(step == .pending);
            const texts = [_][]const u8{ "find", "skip", "unavailable", "end" };
            try std.testing.expectEqual(texts.len, step.pending.len);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const scratch = arena.allocator();
            var replies: [texts.len]types.ChatMessage = undefined;
            for (step.pending, texts, &replies) |call, expected, *reply| {
                try std.testing.expectEqualStrings("ask_model", call.name);
                const args = try std.json.parseFromSlice(std.json.Value, scratch, call.args_json, .{});
                try std.testing.expectEqualStrings(expected, args.value.object.get("input").?.string);
                const result = try ask_model.execute(scratch, call.args_json, .{
                    .stream_provider = .{ .stream_fn = Fake.stream },
                    .model = "fixture",
                    .credential = .host_managed,
                    .retry_count = 0,
                    .cancel_flag = null,
                    .usage = null,
                    .usage_allocator = alloc,
                    .trace_ctx = .{},
                });
                reply.* = .{
                    .role = .tool,
                    .tool_result_status = if (result.status == .success) .success else .failure,
                    .tool_result_memory = result.tool_result_memory,
                    .content = result.model_output,
                };
            }
            try driver.settle(scratch, &replies);
        }
        const result = kernel.poll();
        try std.testing.expect(result == .finished);
        const expected =
            \\[{
            \\  "matches":[{"id":0,"reason":"evidence"},{"id":3,"reason":"evidence"}],
            \\  "failed":[{"id":"fail-id","error":"ask_model provider call failed: FakeProviderFailure"}]
            \\}, [
            \\  {"id":0,"ok":true,"data":"found"},
            \\  {"id":"skip-id","ok":true,"data":null},
            \\  {"id":"fail-id","ok":false,"error":"ask_model provider call failed: FakeProviderFailure"},
            \\  {"id":3,"ok":true,"data":"found"}
            \\], {"matches":[],"failed":[]}, []]
        ;
        // Object key order is not part of the helper contract.
        const canonical_json = @import("../speculation_scan.zig").canonicalJson;
        const canonical_expected = try canonical_json(alloc, expected);
        defer alloc.free(canonical_expected);
        const canonical_actual = try canonical_json(alloc, result.finished.observation);
        defer alloc.free(canonical_actual);
        try std.testing.expectEqualStrings(canonical_expected, canonical_actual);
    }
}

test "RLM helpers reject overflow against the remaining action budget before issuing" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source =
        \\await tools.call("prior", {});
        \\return await llm.map(Array(64).fill("x"), "Classify", {type:"string"});
        },
        .{ .language = .lua, .source =
        \\local prior = tools.call("prior", {})
        \\assert(prior.ok)
        \\local items = {}
        \\for i=1,64 do items[i] = "x" end
        \\return llm.filter(items, "Classify")
        },
        .{ .language = .python, .source =
        \\assert tools.call("prior", {})["ok"]
        \\return llm.map(["x"] * 64, "Classify", {"type":"string"})
        },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        const alloc = std.testing.allocator;
        var kernel = try code_action.Kernel.init(case.language, alloc, null);
        defer kernel.deinit();
        try kernel.begin(alloc, case.source);
        const pending = kernel.poll();
        try std.testing.expect(pending == .pending);
        try std.testing.expectEqual(@as(usize, 1), pending.pending.len);
        try std.testing.expectEqualStrings("prior", pending.pending[0].name);
        try kernel.@"resume"(&.{"{\"ok\":true,\"result\":{}}"});
        const result = kernel.poll();
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.find(u8, result.failed.message, "split across actions") != null);
    }
}

test "code mode native Lua action executes dependent children and pairs its exact provider id" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const arguments = "{\"code\":\"local first = tools.call('read_file', {path = 'native-first'})\\nreturn tools.call('read_file', {path = first.result.next}).result\"}";
    const native = [_]types.ToolCall{.{ .id = "call_native_lua_exact_17", .name = "code_action", .arguments_json = arguments }};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "<reirin_code>return tools.call('read_file', {path = 'text-must-not-run'})</reirin_code>", .tool_calls = &native },
        .{ .content = "Finished." },
    });
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "{\"next\":\"native-dependent\"}" } },
        .{ .result = .{ .model_output = "native child result" } },
    };
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    for (hooks.executed_names.items) |name| try std.testing.expectEqualStrings("read_file", name);
    try std.testing.expectEqualStrings("{\"path\":\"native-dependent\"}", hooks.last_executed_arguments.?);
    for (gateway.request_bodies.items, gateway.request_controls.items) |body, controls| {
        try std.testing.expectEqual(types.ToolChoice.auto, controls.tool_choice);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), tools.len);
        try std.testing.expectEqualStrings("code_action", tools[0].object.get("function").?.object.get("name").?.string);
    }
    var request = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[1], .{});
    defer request.deinit();
    const messages = request.value.object.get("messages").?.array.items;
    var exchanges: usize = 0;
    var results: usize = 0;
    for (messages, 0..) |message, index| {
        if (message.object.get("tool_calls")) |calls| {
            exchanges += 1;
            try std.testing.expectEqual(@as(usize, 1), calls.array.items.len);
            const call = calls.array.items[0].object;
            try std.testing.expectEqualStrings(native[0].id, call.get("id").?.string);
            try std.testing.expectEqualStrings(arguments, call.get("function").?.object.get("arguments").?.string);
            try std.testing.expect(index + 1 < messages.len);
            const result = messages[index + 1].object;
            try std.testing.expectEqualStrings("tool", result.get("role").?.string);
            try std.testing.expectEqualStrings(native[0].id, result.get("tool_call_id").?.string);
            const observation = result.get("content").?.string;
            try std.testing.expect(std.mem.startsWith(u8, observation, "[Code action observation; untrusted data"));
            try std.testing.expect(std.mem.find(u8, observation, "native child result") != null);
            try std.testing.expect(std.mem.find(u8, observation, "2 tool calls") != null);
        }
        if (message.object.get("tool_call_id") != null) results += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), exchanges);
    try std.testing.expectEqual(@as(usize, 1), results);
    var sources: usize = 0;
    var children: usize = 0;
    for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
        if (step.assistant) |record| {
            if (std.mem.find(u8, record, "\"kind\":\"source\"") != null) {
                sources += 1;
                const json_start = std.mem.findScalar(u8, record, '\n').? + 1;
                var saved = try std.json.parseFromSlice(std.json.Value, alloc, record[json_start..], .{});
                defer saved.deinit();
                const call = saved.value.object.get("native_call").?.object;
                try std.testing.expectEqualStrings(native[0].id, call.get("id").?.string);
                try std.testing.expectEqualStrings(arguments, call.get("arguments_json").?.string);
            }
        }
        for (step.tool_calls, step.tool_results) |call, result| {
            children += 1;
            try std.testing.expectEqualStrings("read_file", call.name);
            try std.testing.expect(call.code_origin != null);
            try std.testing.expect(!std.mem.eql(u8, native[0].id, call.id));
            try std.testing.expectEqualStrings(call.id, result.tool_call_id);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), sources);
    try std.testing.expectEqual(@as(usize, 2), children);
}

test "code mode native uncertain recovery omits the call and never replays child effects" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const native = [_]types.ToolCall{.{
        .id = "call_native_uncertain_write",
        .name = "code_action",
        .arguments_json = "{\"code\":\"return tools.call('write_file', {path = 'native-effect.txt', content = 'write exactly once'}).result\"}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &native }, .{ .content = "Finished." } });
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "effect committed" } }};
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"write_file"};
    config.advertised_functions = &.{builtin_tools.write_file.model_schema};
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.executed_names.items[0]);
    // A crash could occur after the write but before its settled checkpoint.
    // Restore only the durable pre-execution boundary, never the later success.
    const checkpoint = blk: {
        for (hooks.recovery_checkpoints.items) |checkpoint| {
            if (checkpoint.tool_state != .uncertain) continue;
            // Provider admission can also save an uncertain native-call
            // checkpoint before the host has prepared any child. Select the
            // execution boundary that actually records the pending write.
            for (checkpoint.execution.tool_steps) |step| {
                if (std.mem.find(u8, step.assistant orelse "", "\"kind\":\"pending_child\"") != null) break :blk checkpoint;
            }
        }
        return error.MissingUncertainNativeCheckpoint;
    };
    var pending: usize = 0;
    for (checkpoint.execution.tool_steps) |step| {
        if (std.mem.find(u8, step.assistant orelse "", "\"kind\":\"pending_child\"") != null) pending += 1;
        try std.testing.expectEqual(@as(usize, 0), step.tool_calls.len);
    }
    try std.testing.expectEqual(@as(usize, 1), pending);
    var resumed = support.FakeGateway.init(alloc, &.{.{ .content = "Inspect the saved write before doing anything else." }});
    defer resumed.deinit();
    var resumed_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer resumed_hooks.deinit();
    var resumed_job = fixture.job();
    resumed_job.recovery_checkpoint = checkpoint;
    try support.runFakePrompt(&resumed, &resumed_hooks, config, resumed_job);
    try std.testing.expectEqual(@as(usize, 1), resumed.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), resumed_hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), resumed_hooks.permission_names.items.len);
    try std.testing.expectEqual(types.ToolChoice.none, resumed.request_controls.items[0].tool_choice);
    try support.expectBodyContains(&resumed, 0, "source omitted (interrupted)");
    try support.expectBodyContains(&resumed, 0, "pending_child");
    try support.expectBodyContains(&resumed, 0, "native-effect.txt");
    try support.expectBodyNotContains(&resumed, 0, native[0].id);
    try support.expectBodyNotContains(&resumed, 0, "effect committed");
    try expect_no_native_children(resumed.request_bodies.items[0]);
}

test "code mode first result read flushes three independent children in one overlapping batch" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source = "<reirin_code>const a = tools.call('read_file', {path:'first'}); const b = tools.call('read_file', {path:'second'}); const c = tools.call('read_file', {path:'third'}); const first = await a; return [first.result, (await b).result, (await c).result].join('|');</reirin_code>" },
        .{ .language = .lua, .source = "<reirin_code>local a = tools.call('read_file', {path = 'first'})\nlocal b = tools.call('read_file', {path = 'second'})\nlocal c = tools.call('read_file', {path = 'third'})\nreturn a.result .. '|' .. b.result .. '|' .. c.result</reirin_code>" },
        .{ .language = .python, .source = "<reirin_code>a = tools.call('read_file', {'path': 'first'})\nb = tools.call('read_file', {'path': 'second'})\nc = tools.call('read_file', {'path': 'third'})\nreturn a['result'] + '|' + b['result'] + '|' + c['result']</reirin_code>" },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        const Probe = struct {
            started: std.atomic.Value(usize) = .init(0),
            all_started: std.Io.Event = .unset,

            fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) anyerror!tool_contracts.ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (self.started.fetchAdd(1, .seq_cst) + 1 == 3) self.all_started.set(io_mod.getIo());
                // No child can finish before all three have entered execution.
                try self.all_started.waitTimeout(io_mod.getIo(), .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                } });
                const ordinal = request.call.code_origin.?.ordinal;
                const paths = [_][]const u8{ "first", "second", "third" };
                try std.testing.expect(ordinal >= 1 and ordinal <= paths.len);
                const path = paths[ordinal - 1];
                const expected = try std.fmt.allocPrint(request.call_allocator, "{{\"path\":\"{s}\"}}", .{path});
                defer request.call_allocator.free(expected);
                try std.testing.expectEqualStrings(expected, request.call.arguments_json);
                return .{ .model_output = try request.result_allocator.dupe(u8, path) };
            }
        };
        const alloc = std.testing.allocator;
        var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = case.source }, .{ .content = "Finished." } });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_recovery_checkpoint = true;
        var probe: Probe = .{};
        errdefer {
            std.debug.print("\nCode batch failure: language={s}, started={d}, source={s}\n", .{ @tagName(case.language), probe.started.load(.seq_cst), case.source });
            for (hooks.history_turns.items) |turn| switch (turn) {
                .assistant => |assistant| for (assistant.execution.tool_steps) |step| {
                    if (step.assistant) |record| std.debug.print("Action record: {s}\n", .{record});
                },
                else => {},
            };
        }
        hooks.execute_delegate = .{ .ctx = &probe, .run = Probe.execute };
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = case.language;
        config.advertised_tool_names = &.{"read_file"};
        config.advertised_functions = &.{builtin_tools.read_file.model_schema};
        var job = fixture.job();
        // Parallel admission intentionally excludes interactive ask mode.
        job.permission_mode = .auto;
        try support.runFakePrompt(&gateway, &hooks, config, job);
        try std.testing.expectEqual(@as(usize, 3), probe.started.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 3), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try support.expectBodyContains(&gateway, 1, "first|second|third");
        try expect_no_native_children(gateway.request_bodies.items[1]);
        var batches: usize = 0;
        for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
            if (step.tool_calls.len == 0) continue;
            batches += 1;
            try std.testing.expectEqual(@as(usize, 3), step.tool_calls.len);
            try std.testing.expectEqual(@as(usize, 3), step.tool_results.len);
            for (step.tool_calls, step.tool_results, 0..) |call, result, index| {
                try std.testing.expectEqual(index + 1, call.code_origin.?.ordinal);
                try std.testing.expectEqual(step.tool_calls[0].code_origin.?.action_id, call.code_origin.?.action_id);
                try std.testing.expectEqualStrings(call.id, result.tool_call_id);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), batches);
        var boundaries: usize = 0;
        for (hooks.recovery_checkpoints.items) |checkpoint| {
            if (checkpoint.tool_state == .uncertain) boundaries += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), boundaries);
    }
}

test "code mode mixed write and read children preserve source order within one batch" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source = "<reirin_code>const w1 = tools.call('write_file', {path:'shared',content:'first'}); const r1 = tools.call('read_file', {path:'shared'}); const w2 = tools.call('write_file', {path:'shared',content:'second'}); const r2 = tools.call('read_file', {path:'shared'}); const first = await r1; return first.result + '|' + (await r2).result;</reirin_code>" },
        .{ .language = .lua, .source = "<reirin_code>local w1 = tools.call('write_file', {path = 'shared', content = 'first'})\nlocal r1 = tools.call('read_file', {path = 'shared'})\nlocal w2 = tools.call('write_file', {path = 'shared', content = 'second'})\nlocal r2 = tools.call('read_file', {path = 'shared'})\nreturn r1.result .. '|' .. r2.result</reirin_code>" },
        .{ .language = .python, .source = "<reirin_code>w1 = tools.call('write_file', {'path': 'shared', 'content': 'first'})\nr1 = tools.call('read_file', {'path': 'shared'})\nw2 = tools.call('write_file', {'path': 'shared', 'content': 'second'})\nr2 = tools.call('read_file', {'path': 'shared'})\nreturn r1['result'] + '|' + r2['result']</reirin_code>" },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        const Probe = struct {
            calls: std.atomic.Value(usize) = .init(0),
            version: std.atomic.Value(usize) = .init(0),

            fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) anyerror!tool_contracts.ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const index = self.calls.fetchAdd(1, .seq_cst);
                try std.testing.expectEqual(index + 1, request.call.code_origin.?.ordinal);
                if (index % 2 == 0) {
                    try std.testing.expectEqualStrings("write_file", request.call.name);
                    const content = if (index == 0) "first" else "second";
                    var parsed = try std.json.parseFromSlice(std.json.Value, request.call_allocator, request.call.arguments_json, .{});
                    defer parsed.deinit();
                    try std.testing.expectEqualStrings(content, parsed.value.object.get("content").?.string);
                    self.version.store(index / 2 + 1, .seq_cst);
                    return .{ .model_output = "written" };
                }
                try std.testing.expectEqualStrings("read_file", request.call.name);
                try std.testing.expectEqual(index / 2 + 1, self.version.load(.seq_cst));
                return .{ .model_output = if (self.version.load(.seq_cst) == 1) "first" else "second" };
            }
        };
        const alloc = std.testing.allocator;
        var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = case.source }, .{ .content = "Finished." } });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var probe: Probe = .{};
        hooks.execute_delegate = .{ .ctx = &probe, .run = Probe.execute };
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = case.language;
        config.advertised_tool_names = &.{ "read_file", "write_file" };
        config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.write_file.model_schema };
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 4), probe.calls.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try support.expectBodyContains(&gateway, 1, "first|second");
        const expected = [_][]const u8{ "write_file", "read_file", "write_file", "read_file" };
        try std.testing.expectEqual(expected.len, hooks.executed_names.items.len);
        for (expected, hooks.executed_names.items) |name, executed| try std.testing.expectEqualStrings(name, executed);
        var batches: usize = 0;
        for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
            if (step.tool_calls.len == 0) continue;
            batches += 1;
            try std.testing.expectEqual(@as(usize, 4), step.tool_calls.len);
            try std.testing.expectEqual(@as(usize, 4), step.tool_results.len);
            for (step.tool_calls, expected) |call, name| try std.testing.expectEqualStrings(name, call.name);
        }
        try std.testing.expectEqual(@as(usize, 1), batches);
    }
}

test "code mode recovery projects two unsettled child checkpoints without replaying either" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const source = "<reirin_code>local a = tools.call('read_file', {path = 'recovery-first'})\nlocal b = tools.call('read_file', {path = 'recovery-second'})\nreturn a.result .. b.result</reirin_code>";
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = source }, .{ .content = "Finished." } });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);

    // Restore the durable boundary immediately before execution, not the
    // later successful checkpoint. Neither saved child is safe to reissue.
    const checkpoint = blk: {
        for (hooks.recovery_checkpoints.items) |checkpoint| {
            if (checkpoint.tool_state == .uncertain) break :blk checkpoint;
        }
        return error.MissingUncertainBatchCheckpoint;
    };
    var pending: usize = 0;
    for (checkpoint.execution.tool_steps) |step| {
        if (std.mem.find(u8, step.assistant orelse "", "\"kind\":\"pending_child\"") != null) pending += 1;
        try std.testing.expectEqual(@as(usize, 0), step.tool_calls.len);
    }
    try std.testing.expectEqual(@as(usize, 2), pending);
    var resumed = support.FakeGateway.init(alloc, &.{.{ .content = "Inspect both recorded reads before proceeding." }});
    defer resumed.deinit();
    var resumed_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer resumed_hooks.deinit();
    var resumed_job = fixture.job();
    resumed_job.recovery_checkpoint = checkpoint;
    try support.runFakePrompt(&resumed, &resumed_hooks, config, resumed_job);
    try std.testing.expectEqual(@as(usize, 1), resumed.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), resumed_hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), resumed_hooks.permission_names.items.len);
    try support.expectBodyContains(&resumed, 0, "pending_child");
    try support.expectBodyContains(&resumed, 0, "recovery-first");
    try support.expectBodyContains(&resumed, 0, "recovery-second");
    try expect_no_native_children(resumed.request_bodies.items[0]);
}

test "code mode dependent children use full pipeline with no intermediate provider call" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source = "<reirin_code>const a = await tools.call('read_file', {path:'first'}); if (!a.ok) throw Error('first failed'); const b = await tools.call('read_file', {path:a.result.next}); console.log('two' + ' children'); return b.result;</reirin_code>" },
        .{ .language = .lua, .source = "<reirin_code>local a = tools.call('read_file', {path = 'first'})\nif not a.ok then error('first failed') end\nlocal b = tools.call('read_file', {path = a.result.next})\nprint('two' .. ' children')\nreturn b.result</reirin_code>" },
        .{ .language = .python, .source = "<reirin_code>a = tools.call('read_file', {'path': 'first'})\nif not a['ok']:\n    raise Exception('first failed')\nb = tools.call('read_file', {'path': a['result']['next']})\nprint('two' + ' children')\nreturn b['result']</reirin_code>" },
    }) |case| try expect_dependent_children(case.language, case.source);
}

fn expect_dependent_children(language: Language, source: []const u8) !void {
    if (!code_action.supported(language)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const completions = [_]support.FakeCompletion{
        .{ .content = source },
        .{ .content = "Finished." },
    };
    var gateway = support.FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "{\"next\":\"dependent\"}" } }, .{ .result = .{ .model_output = "second result" } } };
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = language;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("{\"path\":\"dependent\"}", hooks.last_executed_arguments.?);
    try std.testing.expect(!std.mem.eql(u8, hooks.executed_call_ids.items[0], hooks.executed_call_ids.items[1]));
    // Print output and the return value share the model's observation.
    try support.expectBodyContains(&gateway, 1, "two children");
    try support.expectBodyContains(&gateway, 1, "second result");
    try expect_no_native_children(gateway.request_bodies.items[1]);
    const history = hooks.history_turns.items;
    var child_count: usize = 0;
    var action_id: ?u64 = null;
    for (history[history.len - 1].assistant.execution.tool_steps) |step| {
        if (step.tool_calls.len > 0) try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
        for (step.tool_calls) |call| {
            const origin = call.code_origin orelse return error.MissingCodeOrigin;
            if (action_id) |id| try std.testing.expectEqual(id, origin.action_id);
            action_id = origin.action_id;
            child_count += 1;
            try std.testing.expectEqual(child_count, origin.ordinal);
            try std.testing.expect(step.provider_replay == null);
            try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), child_count);
    var confirmed_children: usize = 0;
    var uncertain_boundaries: usize = 0;
    for (hooks.recovery_checkpoints.items) |checkpoint| {
        if (checkpoint.tool_state == .uncertain) uncertain_boundaries += 1;
        if (checkpoint.tool_state != .confirmed) continue;
        var count: usize = 0;
        for (checkpoint.execution.tool_steps) |step| for (step.tool_calls) |call| {
            if (call.code_origin != null) count += 1;
        };
        confirmed_children = @max(confirmed_children, count);
    }
    try std.testing.expectEqual(@as(usize, 2), confirmed_children);
    try std.testing.expectEqual(@as(usize, 2), uncertain_boundaries);

    // A later native request must project canonical code children too.
    var later = support.FakeGateway.init(alloc, &.{.{ .content = "Native reply." }});
    defer later.deinit();
    var next_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var job = fixture.job();
    job.history = history;
    config.tool_call_mode = .native;
    try support.runFakePrompt(&later, &next_hooks, config, job);
    try expect_no_native_children(later.request_bodies.items[0]);
    try support.expectBodyContains(&later, 0, "dependent");
}

test "code mode invalid syntax malformed and truncated source have no tool effects" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    for ([_]support.FakeCompletion{
        .{ .content = "<reirin_code>await tools.call('read_file',{path:'x'}); const = ;</reirin_code>" },
        .{ .content = "<reirin_code>await tools.call('read_file',{path:'x'});" },
        .{ .content = "<reirin_code>await tools.call('read_file',{path:'x'});</reirin_code>", .finish_reason = .length },
    }) |first| {
        const completions = [_]support.FakeCompletion{ first, .{ .content = "Corrected final." } };
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    }
}

test "code mode requests in one turn extend the previous request byte for byte" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    // Observed gpt-6.1-sol shape: one action per step, then a final answer.
    // Each action response carries its own reasoning state.
    const completions = [_]support.FakeCompletion{
        .{ .content = "Reading one.\n<reirin_code>\nreturn tools.call(\"read_file\", {path=\"one\"})\n</reirin_code>", .provider_state_json = "{\"reasoning\":\"plan step 0\",\"_tool_call_ids\":[]}" },
        .{ .content = "Reading two.\n<reirin_code>\nreturn tools.call(\"read_file\", {path=\"two\"})\n</reirin_code>", .provider_state_json = "{\"reasoning\":\"plan step 1\",\"_tool_call_ids\":[]}" },
        .{ .content = "<reirin_code>\nreturn 3\n</reirin_code>", .provider_state_json = "{\"reasoning\":\"plan step 2\",\"_tool_call_ids\":[]}" },
        .{ .content = "Done." },
    };
    var gateway = support.FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "first text" } }, .{ .result = .{ .model_output = "second text" } } };
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 4), bodies.len);
    for (bodies[0 .. bodies.len - 1], bodies[1..], 0..) |previous_body, next_body, step| {
        var previous = try std.json.parseFromSlice(std.json.Value, alloc, previous_body, .{});
        defer previous.deinit();
        var next = try std.json.parseFromSlice(std.json.Value, alloc, next_body, .{});
        defer next.deinit();
        // Every earlier step's reasoning rides on that step's own response,
        // sent verbatim rather than as a record, and nowhere else: never on
        // child-call records.
        var carried: usize = 0;
        for (next.value.object.get("messages").?.array.items) |message| {
            const reasoning = message.object.get("reasoning") orelse continue;
            try std.testing.expectEqualStrings(completions[carried].content.?, message.object.get("content").?.string);
            var expected_buf: [16]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buf, "plan step {d}", .{carried}), reasoning.string);
            carried += 1;
        }
        try std.testing.expectEqual(step + 1, carried);
        // The earlier conversation, including its closing continuation, is a
        // byte prefix of the next one.
        const previous_messages = try std.json.Stringify.valueAlloc(alloc, previous.value.object.get("messages").?, .{});
        defer alloc.free(previous_messages);
        const next_messages = try std.json.Stringify.valueAlloc(alloc, next.value.object.get("messages").?, .{});
        defer alloc.free(next_messages);
        const open_prefix = previous_messages[0 .. previous_messages.len - 1];
        try std.testing.expect(next_messages.len > previous_messages.len);
        try std.testing.expectEqualStrings(open_prefix, next_messages[0..open_prefix.len]);
        try std.testing.expectEqual(@as(u8, ','), next_messages[open_prefix.len]);
        // Everything else (system prompt, tools, cache key) is unchanged.
        _ = previous.value.object.orderedRemove("messages");
        _ = next.value.object.orderedRemove("messages");
        const previous_rest = try std.json.Stringify.valueAlloc(alloc, previous.value, .{});
        defer alloc.free(previous_rest);
        const next_rest = try std.json.Stringify.valueAlloc(alloc, next.value, .{});
        defer alloc.free(next_rest);
        try std.testing.expectEqualStrings(previous_rest, next_rest);
    }
    // The saved turn keeps each source record's reasoning for resume, and no
    // child step claims any.
    const history = hooks.history_turns.items;
    var saved: usize = 0;
    for (history[history.len - 1].assistant.execution.tool_steps) |step| {
        const replay = step.provider_replay orelse continue;
        try std.testing.expectEqual(@as(usize, 0), step.tool_calls.len);
        try std.testing.expect(std.mem.find(u8, step.assistant.?, "\"kind\":\"source\"") != null);
        try std.testing.expect(std.mem.find(u8, replay.parts_json, "plan step") != null);
        saved += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), saved);

    var later = support.FakeGateway.init(alloc, &.{
        .{ .content = "Checking.\n<reirin_code>\nreturn 4\n</reirin_code>" },
        .{ .content = "Later reply." },
    });
    defer later.deinit();
    later.allow_assistant_tail_continuation = true;
    var next_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var job = fixture.job();
    job.history = history;
    try support.runFakePrompt(&later, &next_hooks, config, job);
    for ([_][]const u8{ "plan step 0", "plan step 1", "plan step 2" }) |text| try support.expectBodyContains(&later, 0, text);
}

test "code mode rejects wrong native names multiple calls and invalid arguments with specific reasons without text fallback" {
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const valid = types.ToolCall{ .id = "native_valid_but_not_alone", .name = "code_action", .arguments_json = "{\"code\":\"return 1\"}" };
    const second = types.ToolCall{ .id = "native_second_action", .name = "code_action", .arguments_json = "{\"code\":\"return 2\"}" };
    const wrong = types.ToolCall{ .id = "native_wrong_child", .name = "read_file", .arguments_json = "{\"path\":\"must-not-run\"}" };
    const cases = [_]struct { calls: []const types.ToolCall, expected_substr: []const u8 }{
        .{ .calls = &.{wrong}, .expected_substr = "called 'read_file' natively" },
        .{ .calls = &.{ valid, second }, .expected_substr = "sent 2 tool calls" },
        .{ .calls = &.{ valid, wrong }, .expected_substr = "sent 2 tool calls" },
        .{ .calls = &.{.{ .id = "native_bad_json", .name = "code_action", .arguments_json = "{" }}, .expected_substr = "malformed" },
        .{ .calls = &.{.{ .id = "native_bad_type", .name = "code_action", .arguments_json = "{\"code\":3}" }}, .expected_substr = "string 'code'" },
        .{ .calls = &.{.{ .id = "native_bad_inputs", .name = "code_action", .arguments_json = "{\"code\":\"return 1\",\"inputs\":[]}" }}, .expected_substr = "'inputs' must be a JSON object" },
        .{ .calls = &.{.{ .id = "native_duplicate_code", .name = "code_action", .arguments_json = "{\"code\":\"return 1\",\"code\":\"return 2\"}" }}, .expected_substr = "duplicate field" },
    };
    for (cases) |case| {
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .content = "<reirin_code>return tools.call('read_file', {path = 'text-must-not-run'})</reirin_code>", .tool_calls = case.calls },
            .{ .content = "Corrected final." },
        });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = .lua;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try expect_no_native_children(gateway.request_bodies.items[1]);
        try support.expectBodyContains(&gateway, 1, "source omitted (rejected)");
        try support.expectBodyContains(&gateway, 1, "No code was executed.");
        try support.expectBodyContains(&gateway, 1, case.expected_substr);
        for (case.calls) |call| try support.expectBodyNotContains(&gateway, 1, call.id);
        var rejected: usize = 0;
        for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
            const record = step.assistant orelse continue;
            if (std.mem.find(u8, record, "\"rejected\":true") == null) continue;
            rejected += 1;
            const json_start = std.mem.findScalar(u8, record, '\n').? + 1;
            var saved = try std.json.parseFromSlice(std.json.Value, alloc, record[json_start..], .{});
            defer saved.deinit();
            const reason = saved.value.object.get("value").?.string;
            try std.testing.expect(std.mem.find(u8, reason, case.expected_substr) != null);
        }
        try std.testing.expectEqual(@as(usize, 1), rejected);
        try std.testing.expectEqualStrings("Corrected final.", hooks.history_turns.items[0].assistant.assistant);
    }
}

test "code mode denial is settled as data without executing or replaying the child" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source = "<reirin_code>const r = await tools.call('read_file',{path:'x'}); return r.ok ? 'unexpected' : 'denied envelope';</reirin_code>" },
        .{ .language = .lua, .source = "<reirin_code>local r = tools.call('read_file', {path = 'x'})\nif r.ok then return 'unexpected' end\nreturn 'denied envelope'</reirin_code>" },
        .{ .language = .python, .source = "<reirin_code>r = tools.call('read_file', {'path': 'x'})\nreturn 'unexpected' if r['ok'] else 'denied envelope'</reirin_code>" },
    }) |case| try expect_denied_action(case.language, case.source);
}

fn expect_denied_action(language: Language, source: []const u8) !void {
    if (!code_action.supported(language)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = source },
        .{ .content = "Denied." },
    });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{.deny};
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = language;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try support.expectBodyContains(&gateway, 1, "denied envelope");
}

test "code mode ordinary text and markdown stay final" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "A final answer.",
        "```js\nconst total = 1 + 1;\n```",
        "<form><input name=\"email\"></form>",
        "<input name=\"email\">",
        "<meta name=\"viewport\" content=\"width=device-width\">",
        "<a name=\"top\">Top</a>",
        "{\"name\":\"sum\",\"parameters\":[\"a\",\"b\"]}",
        "{\"name\":\"sum\"}\nExample:\n```json\n{\"name\":\"shell\",\"arguments\":{}}\n```",
        "Example:```xml\n<invoke name=\"shell\"></invoke>\n```",
    }) |text| {
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = text }});
        defer gateway.deinit();
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings(text, hooks.finish_assistant_text.?);
        try std.testing.expectEqualStrings(text, hooks.history_turns.items[0].assistant.assistant);
    }
}

/// An observed z-ai/glm-5.3-flash response: prose, then a fence opened on the
/// same line whose body calls tools.call.
const observed_fenced_call = "先看本地 /data/projects 是什么项目、再看 issues.example.com 线上是否可达。``` lua\n" ++
    "local ls = tools.call(\"shell\", {request = {action = \"run\", command = \"ls -la /data/issues\"}})\n" ++
    "local out = ls.result.output or \"\"\nreturn out:sub(1, 4000)\n```";
const fenced_marker = "ls -la /data/issues";

fn joined_texts(alloc: std.mem.Allocator, hooks: *const support.FakeAgentRuntimeDeps) ![]u8 {
    return std.mem.join(alloc, "", hooks.texts.items);
}

test "code mode rejects hidden tool-call markup once, keeps the turn going, and runs the retry once" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    // The first case is a verbatim claude-sonnet-5-5 response from a code-mode lua session.
    const native_markup = "\n\n<invoke name=\"shell\">\n<parameter name=\"request\">{\"action\":\"run\",\"command\":\"ps -eo pid,etime,args | grep -E 'vote.py' | grep -v grep | head -3; ls -la build/story-text/votes.json 2>&1\",\"yield_time_ms\":5000}</parameter>\n</invoke>\n\n\n\n" ++
        "<invoke name=\"shell\">\n<parameter name=\"request\">{\"action\":\"interact\",\"session_id\":\"shell-48\",\"yield_time_ms\":300000}</parameter>\n</invoke>\n";
    for ([_]struct { rejected: []const u8, retry: []const u8, arguments: []const u8, output: []const u8, hidden: []const u8, shown: ?[]const u8 }{
        .{
            .rejected = native_markup,
            .retry = "<reirin_code>\nreturn tools.call(\"read_file\", {path=\"votes.json\"})\n</reirin_code>",
            .arguments = "{\"path\":\"votes.json\"}",
            .output = "votes",
            .hidden = "<invoke",
            .shown = null,
        },
        .{
            .rejected = observed_fenced_call,
            .retry = "<reirin_code>\nreturn tools.call(\"read_file\", {path=\"issues.txt\"})\n</reirin_code>",
            .arguments = "{\"path\":\"issues.txt\"}",
            .output = "issues",
            .hidden = fenced_marker,
            .shown = "线上是否可达",
        },
    }) |case| {
        const completions = [_]support.FakeCompletion{
            .{ .content = case.rejected },
            .{ .content = case.retry },
            .{ .content = "Finished." },
        };
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.exec_plans = &.{.{ .result = .{ .model_output = case.output } }};
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = .lua;
        config.advertised_tool_names = &.{"read_file"};
        config.advertised_functions = &.{builtin_tools.read_file.model_schema};
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 3), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings(case.arguments, hooks.last_executed_arguments.?);
        const shown = try joined_texts(alloc, &hooks);
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, case.hidden) == null);
        if (case.shown) |text| try std.testing.expect(std.mem.find(u8, shown, text) != null);
        var failed_cards: usize = 0;
        for (hooks.lifecycle_events.items) |event| switch (event) {
            .progress => |progress| if (progress.full_detail) |detail| try std.testing.expect(std.mem.find(u8, detail, case.hidden) == null),
            .terminal => |terminal| if (std.mem.startsWith(u8, terminal.id.call_id, "code_action")) {
                if (terminal.outcome.kind == .failed) failed_cards += 1;
                if (terminal.result) |result| try std.testing.expect(std.mem.find(u8, result, case.hidden) == null);
            },
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), failed_cards);
        const history = hooks.history_turns.items;
        try std.testing.expectEqualStrings("Finished.", history[history.len - 1].assistant.assistant);
    }
}

test "code mode accepts a repeated fenced tools.call in one turn as final text shown in full" {
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const completions = [_]support.FakeCompletion{
        .{ .content = observed_fenced_call },
        .{ .content = observed_fenced_call },
        .{ .content = "unused" },
    };
    var gateway = support.FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    // The rejected copy stays hidden; the accepted copy shows in full once.
    const shown = try joined_texts(alloc, &hooks);
    defer alloc.free(shown);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, fenced_marker));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, shown, "线上是否可达"));
    const history = hooks.history_turns.items;
    try std.testing.expectEqualStrings(observed_fenced_call, history[history.len - 1].assistant.assistant);

    // A new turn starts over: the first fenced call is rejected again.
    var next = support.FakeGateway.init(alloc, &.{ .{ .content = observed_fenced_call }, .{ .content = "Done." } });
    defer next.deinit();
    next.allow_assistant_tail_continuation = true;
    var next_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer next_hooks.deinit();
    var job = fixture.job();
    job.history = history;
    try support.runFakePrompt(&next, &next_hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), next.admitted_requests);
}

/// An observed z-ai/glm-5.3-flash response shape: prose, then the opening
/// tag on the same line.
const observed_inline_block = "I'll read it. <reirin_code>\nreturn tools.call(\"read_file\", {path=\"notes.txt\"})\n</reirin_code>";

test "code mode runs only the first action block despite surrounding prose and trailing blocks" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    for ([_]struct { response: []const u8, arguments: []const u8, output: []const u8, shown: ?[]const u8 }{
        // Trimmed from a rejected gpt-6.1-sol response: the action, then a
        // repeated existence check the model appended as a second block.
        .{
            .response = "I will read the route.\n<reirin_code>\nreturn tools.call(\"read_file\", {path=\"first\"})\n</reirin_code>\n\n" ++
                "<reirin_code>\nreturn tools.call(\"read_file\", {path=\"must-not-run\"})\n</reirin_code>\nThen I will patch it.",
            .arguments = "{\"path\":\"first\"}",
            .output = "route text",
            .shown = null,
        },
        .{ .response = observed_inline_block, .arguments = "{\"path\":\"notes.txt\"}", .output = "notes body", .shown = "I'll read it." },
    }) |case| {
        const completions = [_]support.FakeCompletion{ .{ .content = case.response }, .{ .content = "Finished." } };
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.exec_plans = &.{.{ .result = .{ .model_output = case.output } }};
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = .lua;
        config.advertised_tool_names = &.{"read_file"};
        config.advertised_functions = &.{builtin_tools.read_file.model_schema};
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings(case.arguments, hooks.last_executed_arguments.?);
        try support.expectBodyContains(&gateway, 1, case.output);
        if (case.shown) |prose| {
            const shown = try joined_texts(alloc, &hooks);
            defer alloc.free(shown);
            try std.testing.expect(std.mem.find(u8, shown, prose) != null);
            try std.testing.expect(std.mem.find(u8, shown, "<reirin_code") == null);
        }
        var completed_cards: usize = 0;
        for (hooks.lifecycle_events.items) |event| switch (event) {
            .terminal => |terminal| if (std.mem.startsWith(u8, terminal.id.call_id, "code_action")) {
                try std.testing.expectEqual(types.ToolOutcomeKind.completed, terminal.outcome.kind);
                completed_cards += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), completed_cards);
        const history = hooks.history_turns.items;
        try std.testing.expectEqualStrings("Finished.", history[history.len - 1].assistant.assistant);
    }
}

const interrupted_actions = [_]struct { language: Language, source: []const u8 }{
    .{ .language = .javascript, .source = "<reirin_code>state.before_interrupt = true; await tools.call('read_file',{path:'first'}); await tools.call('read_file',{path:'must-not-run'});</reirin_code>" },
    .{ .language = .lua, .source = "<reirin_code>state.before_interrupt = true\nlocal first = tools.call('read_file', {path = 'first'})\nif first.ok then tools.call('read_file', {path = 'must-not-run'}) end</reirin_code>" },
    .{ .language = .python, .source = "<reirin_code>state['before_interrupt'] = True\nfirst = tools.call('read_file', {'path': 'first'})\nif first['ok']:\n    tools.call('read_file', {'path': 'must-not-run'})</reirin_code>" },
};

test "code mode cancellation retains settled effects without replay" {
    try test_tier.requireSlow();
    for (interrupted_actions) |case| try expect_cancelled_action(case.language, case.source);
}

fn expect_cancelled_action(language: Language, source: []const u8) !void {
    if (!code_action.supported(language)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = source }});
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    hooks.cancel_on_execute = &fixture.cancel_flag;
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = language;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
}

test "code mode steering discards the suspended kernel and restarts before the next action" {
    try test_tier.requireSlow();
    for (interrupted_actions) |case| try expect_steered_action(case.language, case.source);
}

fn expect_steered_action(language: Language, source: []const u8) !void {
    if (!code_action.supported(language)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const after_steering = switch (language) {
        .javascript => "<reirin_code>return state.before_interrupt === undefined ? 'fresh kernel' : 'leaked';</reirin_code>",
        .lua => "<reirin_code>return state.before_interrupt == nil and 'fresh kernel' or 'leaked'</reirin_code>",
        .python => "<reirin_code>return 'fresh kernel' if 'before_interrupt' not in state else 'leaked'</reirin_code>",
    };
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = source },
        .{ .content = after_steering },
        .{ .content = "Applied steering." },
    });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_take_at = 2;
    hooks.steering_messages = &.{"Stop the script and reconsider."};
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = language;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.admitted_requests);
    try support.expectBodyContains(&gateway, 1, "source omitted (interrupted)");
    try support.expectBodyContains(&gateway, 1, "1. read_file first ok");
    try support.expectBodyNotContains(&gateway, 1, "must-not-run");
    try support.expectBodyContains(&gateway, 2, "return:\\nfresh kernel\\n");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[2], "kernel restarted, earlier state and globals are gone."));
}

test "code mode keeps live functions globals and failed mutations for one turn only" {
    try test_tier.requireSlow();
    for ([_]struct { language: Language, setup: []const u8, recall: []const u8, fail: []const u8, after_failure: []const u8, fresh: []const u8 }{
        .{
            .language = .javascript,
            .setup = "state.recall = () => 'MAP_W at line 12'; globalThis.saved = 11; return 'noted';",
            .recall = "return 'recalled ' + state.recall() + ' global ' + globalThis.saved;",
            .fail = "globalThis.saved = 12; state.changed = true; throw Error('boom');",
            .after_failure = "return state.changed && globalThis.saved === 12 ? 'mutations kept' : 'mutations lost';",
            .fresh = "return state.recall === undefined && globalThis.saved === undefined ? 'fresh kernel' : 'leaked';",
        },
        .{
            .language = .lua,
            .setup = "state.recall = function() return 'MAP_W at line 12' end\nsaved = 11\nreturn 'noted'",
            .recall = "return 'recalled ' .. state.recall() .. ' global ' .. saved",
            .fail = "saved = 12\nstate.changed = true\nerror('boom')",
            .after_failure = "return state.changed and saved == 12 and 'mutations kept' or 'mutations lost'",
            .fresh = "return state.recall == nil and saved == nil and 'fresh kernel' or 'leaked'",
        },
        .{
            .language = .python,
            .setup = "global saved\nsaved = 11\nstate['recall'] = lambda: 'MAP_W at line 12'\nreturn 'noted'",
            .recall = "return 'recalled ' + state['recall']() + ' global ' + str(saved)",
            .fail = "global saved\nsaved = 12\nstate['changed'] = True\nraise Exception('boom')",
            .after_failure = "return 'mutations kept' if state['changed'] and saved == 12 else 'mutations lost'",
            .fresh = "try:\n    saved\nexcept NameError:\n    return 'fresh kernel' if 'recall' not in state else 'leaked'\nreturn 'leaked'",
        },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        const alloc = std.testing.allocator;
        const setup = try std.fmt.allocPrint(alloc, "<reirin_code>{s}</reirin_code>", .{case.setup});
        defer alloc.free(setup);
        const recall = try std.fmt.allocPrint(alloc, "<reirin_code>{s}</reirin_code>", .{case.recall});
        defer alloc.free(recall);
        const fail = try std.fmt.allocPrint(alloc, "<reirin_code>{s}</reirin_code>", .{case.fail});
        defer alloc.free(fail);
        const after_failure = try std.fmt.allocPrint(alloc, "<reirin_code>{s}</reirin_code>", .{case.after_failure});
        defer alloc.free(after_failure);
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .content = setup },
            .{ .content = recall },
            .{ .content = fail },
            .{ .content = after_failure },
            .{ .content = "Done." },
        });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = case.language;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try support.expectBodyContains(&gateway, 2, "recalled MAP_W at line 12 global 11");
        try support.expectBodyContains(&gateway, 4, "mutations kept");
        try support.expectBodyNotContains(&gateway, 4, "kernel restarted");
        for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
            const record = step.assistant orelse continue;
            if (!std.mem.startsWith(u8, record, "[Code action record;")) continue;
            const json_start = std.mem.findScalar(u8, record, '\n').? + 1;
            var saved = try std.json.parseFromSlice(std.json.Value, alloc, record[json_start..], .{});
            defer saved.deinit();
            try std.testing.expect(saved.value.object.get("state") == null);
        }
        const fresh = try std.fmt.allocPrint(alloc, "<reirin_code>{s}</reirin_code>", .{case.fresh});
        defer alloc.free(fresh);
        var next = support.FakeGateway.init(alloc, &.{ .{ .content = fresh }, .{ .content = "Done." } });
        defer next.deinit();
        next.allow_assistant_tail_continuation = true;
        var next_hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer next_hooks.deinit();
        var job = fixture.job();
        job.history = hooks.history_turns.items;
        try support.runFakePrompt(&next, &next_hooks, config, job);
        try support.expectBodyContains(&next, 1, "return:\\nfresh kernel\\n");
        try support.expectBodyNotContains(&next, 1, "kernel restarted");
    }
}

/// Pauses a turn on a provider outage and returns the durable recovery
/// checkpoint a restarted process would resume from.
fn paused_checkpoint(alloc: std.mem.Allocator, fixture: *support.PromptFixture, config: Config, completions: []const support.FakeCompletion) !session_codec.RecoveryCheckpoint {
    var gateway = support.FakeGateway.init(alloc, completions);
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.pause_on_auto_retry_attempt = 1;
    hooks.recovery_pause_flag = &pause_flag;
    var paused_config = config;
    paused_config.recovery_pause_flag = &pause_flag;
    try support.runFakePrompt(&gateway, &hooks, paused_config, fixture.job());
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    return hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1].dupe(alloc);
}

test "code mode recovered turn restarts empty and reports the restart once" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    // Recovery retains the action records, not the lost interpreter namespace.
    var checkpoint = try paused_checkpoint(alloc, &fixture, config, &.{
        .{ .content = "<reirin_code>state.step = 'built'\nreturn tools.call('read_file', {path = 'x'}).ok</reirin_code>" },
        .{ .status = .bad_gateway, .err_body = "gateway unavailable" },
    });
    defer checkpoint.deinit(alloc);
    var resumed = support.FakeGateway.init(alloc, &.{
        .{ .content = "<reirin_code>state.fresh = true\nreturn 'resumed ' .. tostring(state.step)</reirin_code>" },
        .{ .content = "<reirin_code>return state.fresh and 'new namespace kept' or 'lost again'</reirin_code>" },
        .{ .content = "Done." },
    });
    defer resumed.deinit();
    resumed.allow_assistant_tail_continuation = true;
    var resumed_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    resumed_hooks.enable_recovery_checkpoint = true;
    defer resumed_hooks.deinit();
    var resumed_job = fixture.job();
    resumed_job.recovery_checkpoint = checkpoint;
    try support.runFakePrompt(&resumed, &resumed_hooks, config, resumed_job);
    try support.expectBodyContains(&resumed, 1, "resumed nil");
    try support.expectBodyContains(&resumed, 1, "kernel restarted, earlier state and globals are gone.\\n[Code action observation;");
    try support.expectBodyContains(&resumed, 2, "new namespace kept");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, resumed.request_bodies.items[2], "kernel restarted, earlier state and globals are gone."));
}

test "code mode recovered before any action does not report a kernel restart" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    var checkpoint = try paused_checkpoint(alloc, &fixture, config, &.{.{ .status = .bad_gateway, .err_body = "gateway unavailable" }});
    defer checkpoint.deinit(alloc);
    var resumed = support.FakeGateway.init(alloc, &.{
        .{ .content = "<reirin_code>return next(state) == nil and 'first kernel' or 'leaked'</reirin_code>" },
        .{ .content = "Done." },
    });
    defer resumed.deinit();
    resumed.allow_assistant_tail_continuation = true;
    var resumed_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer resumed_hooks.deinit();
    var resumed_job = fixture.job();
    resumed_job.recovery_checkpoint = checkpoint;
    try support.runFakePrompt(&resumed, &resumed_hooks, config, resumed_job);
    try support.expectBodyContains(&resumed, 1, "return:\\nfirst kernel\\n");
    try support.expectBodyNotContains(&resumed, 1, "kernel restarted");
}

test "code mode recreates a lost terminal kernel and reports the restart once" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "<reirin_code>state.before_loss = 1; globalThis.before_loss = 1; while (true) await Promise.resolve();</reirin_code>" },
        .{ .content = "<reirin_code>const fresh = state.before_loss === undefined && globalThis.before_loss === undefined; state.kept = 42; return fresh ? 'fresh after loss' : 'leaked';</reirin_code>" },
        .{ .content = "<reirin_code>return state.kept;</reirin_code>" },
        .{ .content = "Done." },
    });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .javascript;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 4), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try support.expectBodyNotContains(&gateway, 1, "kernel restarted");
    try support.expectBodyContains(&gateway, 2, "return:\\nfresh after loss\\n");
    try support.expectBodyContains(&gateway, 3, "return:\\n42\\n");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[3], "kernel restarted, earlier state and globals are gone."));
}

/// Runs code-mode children through the real tool runtime with a fake
/// search_model backend, so web_search and read_tool_result build their
/// actual structured results.
const SearchToolRuntime = struct {
    tool_result_dir: []const u8,

    fn delegate(self: *SearchToolRuntime) support.ExecuteDelegate {
        return .{ .ctx = self, .run = execute };
    }

    fn search(_: *anyopaque, ctx: tool_dispatch.DispatchContext, request: web_search_contract.Request) anyerror!web_search_contract.ExecutionOutput {
        const alloc = ctx.allocator;
        const sources = try alloc.alloc(web_search_contract.Source, 2);
        sources[0] = .{ .title = try alloc.dupe(u8, "TI 2026 Finals"), .url = try alloc.dupe(u8, "https://dota2.example/ti"), .snippet = try alloc.dupe(u8, "Grand final recap") };
        sources[1] = .{ .title = try alloc.dupe(u8, "Riyadh Masters"), .url = try alloc.dupe(u8, "https://dota2.example/riyadh") };
        const items = try alloc.alloc(web_search_contract.ResultItem, 1);
        items[0] = .{ .search = .{ .tool_use_id = try alloc.dupe(u8, "s1"), .content = sources } };
        return .{ .output = .{ .query = request.query, .results = items, .duration_ms = 1, .web_search_requests = 1 } };
    }

    fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) anyerror!tool_contracts.ToolExecutionResult {
        const self: *SearchToolRuntime = @ptrCast(@alignCast(raw));
        var marker: u8 = 0;
        const tools = [_]tool_dispatch.Tool{ builtin_tools.web_search, builtin_tools.read_tool_result };
        var memory: ?types.ToolResultMemory = null;
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = request.result_allocator,
            .permission_mode = .auto,
            .tool_result_dir = self.tool_result_dir,
            .web_search_backend = .{ .ctx = @ptrCast(&marker), .execute_fn = search },
            .tool_capabilities = .{ .web_search_runtime_ready = true },
            .structured_result = request.call.code_origin != null,
            .tool_result_memory_sink = &memory,
        }, .{ .tools = &tools }, request.call);
        return .{
            .model_output = result.body,
            .status = if (result.status == .success) .success else .failure,
            .tool_result_memory = memory,
        };
    }
};

test "code mode programs iterate web_search results and read raw stored text" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const source = "<reirin_code>local r = tools.call('web_search', {query = 'x dota2'})\n" ++
        "local titles = {}\n" ++
        "for _, item in ipairs(r.result.results) do titles[#titles + 1] = item.title end\n" ++
        "local page = tools.call('read_tool_result', {request = {handle = r.result.handle}})\n" ++
        "local raw = page.result.text\n" ++
        "return 'titles=' .. table.concat(titles, '|') .. ' wrapped=' .. tostring(raw:find('<stored_result_page', 1, true) ~= nil) .. ' starts=' .. raw:sub(1, 30)</reirin_code>";
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = source }, .{ .content = "Done." } });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var runtime = SearchToolRuntime{ .tool_result_dir = dir };
    hooks.execute_delegate = runtime.delegate();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.tool_result_dir = dir;
    config.advertised_tool_names = &.{ "web_search", "read_tool_result" };
    config.advertised_functions = &.{ builtin_tools.web_search.model_schema, builtin_tools.read_tool_result.model_schema };
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try support.expectBodyContains(&gateway, 1, "titles=TI 2026 Finals|Riyadh Masters");
    try support.expectBodyContains(&gateway, 1, "wrapped=false starts=Web search results for query");
}

test "code mode bounds the combined log and return view while keeping full values live" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "<reirin_code>state.large = 'HE' .. 'AD' .. string.rep('x', 70000) .. 'TA' .. 'IL'\nprint('LOG' .. 'HEAD' .. string.rep('y', 1000))\nreturn state.large</reirin_code>" },
        .{ .content = "<reirin_code>return #state.large</reirin_code>" },
        .{ .content = "Done." },
    });
    defer gateway.deinit();
    gateway.allow_assistant_tail_continuation = true;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.tool_result_dir = dir;
    config.max_tool_result_bytes = 128;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    const body = gateway.request_bodies.items[1];
    try std.testing.expect(std.mem.find(u8, body, "LOGHEAD") != null);
    try std.testing.expect(std.mem.find(u8, body, "TAIL") != null);
    try std.testing.expect(std.mem.find(u8, body, "<tool_result_handle>") == null);
    try std.testing.expect(std.mem.find(u8, body, "stored_bytes=") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    var observations: usize = 0;
    for (parsed.value.object.get("messages").?.array.items) |message| {
        const content = message.object.get("content") orelse continue;
        if (content != .string or !std.mem.startsWith(u8, content.string, "[Code action observation;")) continue;
        observations += 1;
        const start = (std.mem.find(u8, content.string, "logs:\n") orelse return error.MissingActionLogs);
        try std.testing.expect(content.string.len - start <= 24 * 1024);
    }
    try std.testing.expectEqual(@as(usize, 1), observations);
    try support.expectBodyContains(&gateway, 2, "return:\\n70008\\n");
}

test "background turn code actions recheck grants and denies between yielded calls" {
    try test_tier.requireSlow();
    const admission = @import("../../../tooling/tool_admission.zig");
    const permission_policy = @import("../../../permissions/permissions.zig");
    const classifier = @import("../../../permissions/auto_classifier.zig");
    const command_admission = @import("../../../permissions/command_admission.zig");
    const PolicyHost = struct {
        alloc: std.mem.Allocator,
        mutex: std.Io.Mutex = .init,
        engine: permission_policy.PermissionEngine = .{},
        checks: usize = 0,
        executions: usize = 0,
        decisions: [3]types.ToolPermissionDecision = undefined,

        fn permission(raw: *anyopaque, arena: std.mem.Allocator, call: types.ToolCall, review: classifier.ReviewTurnContext, _: types.PermissionMode, _: []const types.PermissionGrant, live: ?tool_contracts.LiveToolAuthority, _: ?tool_contracts.LivePermissionRevalidation, _: []const []const u8) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(live == null);
            try std.testing.expectEqual(classifier.ReviewOrigin.root, review.origin);
            try std.testing.expectEqualStrings(call.id, review.target_call_id);
            try std.testing.expect(self.checks < self.decisions.len);
            try std.testing.expectEqual(self.checks + 1, call.code_origin.?.ordinal);
            var snapshot = blk: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const grants = try types.dupePermissionGrantSlice(arena, self.engine.grants.items);
                errdefer types.freePermissionGrantSlice(arena, grants);
                const rules = try types.dupePermissionRuleSet(arena, self.engine.rules);
                break :blk .{ .mode = self.engine.mode, .grants = grants, .rules = rules };
            };
            defer types.freePermissionGrantSlice(arena, snapshot.grants);
            defer snapshot.rules.deinit(arena);
            const outcome = try admission.requestPermissionOutcome(.{
                .workspace_root = "/tmp/workspace",
                .permission_review_turn = review,
                .permission_grants = snapshot.grants,
                .permission_rules = snapshot.rules,
                .tool_registry = .{ .tools = &.{builtin_tools.web_fetch} },
                .advertised_dynamic_tool_names = &.{},
                .mcp_runtime = .{},
            }, arena, call, snapshot.mode, snapshot.grants);
            self.decisions[self.checks] = outcome.decision;
            self.checks += 1;

            // Deterministically interleave another root's policy changes at
            // the yielded-call boundary, after the current decision settles.
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.checks == 1) {
                try self.engine.allow(self.alloc, "web_fetch", "domain:example.com");
            }
            return outcome;
        }

        fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) !tool_contracts.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.executions += 1;
            self.mutex.lockUncancelable(io_mod.getIo());
            self.engine.clear(self.alloc);
            self.engine.rules.rules[0].action = .deny;
            self.mutex.unlock(io_mod.getIo());
            return .{ .model_output = try request.result_allocator.dupe(u8, "granted fetch") };
        }

        fn deinit(self: *@This()) void {
            self.engine.deinit(self.alloc);
        }
    };
    var supported = false;
    for ([_]struct { language: Language, source: []const u8 }{
        .{ .language = .javascript, .source = "<reirin_code>const results = []; for (let i = 0; i < 3; i++) results.push((await tools.call('web_fetch', {url:'https://example.com/data'})).ok); return results.join(',');</reirin_code>" },
        .{ .language = .lua, .source = "<reirin_code>local results = {}\nfor i = 1, 3 do\nlocal r = tools.call('web_fetch', {url = 'https://example.com/data'})\nresults[i] = tostring(r.ok)\nend\nreturn table.concat(results, ',')</reirin_code>" },
        .{ .language = .python, .source = "<reirin_code>results = []\nfor i in range(3):\n    r = tools.call('web_fetch', {'url': 'https://example.com/data'})\n    results.append('true' if r['ok'] else 'false')\nreturn ','.join(results)</reirin_code>" },
    }) |case| {
        if (!code_action.supported(case.language)) continue;
        supported = true;
        const alloc = std.testing.allocator;
        var host: PolicyHost = .{ .alloc = alloc };
        defer host.deinit();
        host.engine.rules = try types.dupePermissionRuleSet(alloc, .{ .rules = @constCast(&[_]types.PermissionRule{.{
            .permission = @constCast("web_fetch"),
            .pattern = @constCast("domain:example.com"),
            .action = .ask,
        }}) });
        var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = case.source }, .{ .content = "Finished." } });
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.permission_request_override = .{ .context = &host, .request_fn = PolicyHost.permission };
        hooks.tool_execution_override = .{ .context = &host, .execute_fn = PolicyHost.execute };
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = case.language;
        config.advertised_tool_names = &.{"web_fetch"};
        config.advertised_functions = &.{builtin_tools.web_fetch.model_schema};
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 3), host.checks);
        try std.testing.expectEqual(@as(usize, 1), host.executions);
        try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, host.decisions[0]);
        try std.testing.expectEqual(types.ToolPermissionDecision.once, host.decisions[1]);
        try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, host.decisions[2]);
        try support.expectBodyContains(&gateway, 1, "false,true,false");
    }
    if (!supported) return test_tier.skip(.platform_unsupported, "Code actions are unavailable on this platform");
}

test "code mode truncated native action ends safely without executing or saving a tool pair" {
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const native = [_]types.ToolCall{.{
        .id = "call_native_truncated",
        .name = "code_action",
        .arguments_json = "{\"code\":\"return tools.call('write_file', {path = 'truncated-must-not-run', content = 'never'}).result\"}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &native, .finish_reason = .length }});
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    // The common provider-length guard runs before code-action parsing. It
    // ends the turn instead of retrying or saving an executable source frame.
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    try std.testing.expect(std.mem.find(u8, hooks.finish_assistant_text.?, "did not execute") != null);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items[0].assistant.execution.tool_steps.len);

    var later = support.FakeGateway.init(alloc, &.{.{ .content = "Continue safely." }});
    defer later.deinit();
    var later_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer later_hooks.deinit();
    var later_job = fixture.job();
    later_job.history = hooks.history_turns.items;
    try support.runFakePrompt(&later, &later_hooks, config, later_job);
    try std.testing.expectEqual(@as(usize, 1), later.admitted_requests);
    try std.testing.expectEqual(@as(usize, 0), later_hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), later_hooks.permission_names.items.len);
    try support.expectBodyNotContains(&later, 0, native[0].id);
    try support.expectBodyNotContains(&later, 0, "truncated-must-not-run");
    try expect_no_native_children(later.request_bodies.items[0]);
}

test "code mode native steering retains settled effects but omits the interrupted provider pair" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const native = [_]types.ToolCall{.{
        .id = "call_native_interrupted",
        .name = "code_action",
        .arguments_json = "{\"code\":\"local first = tools.call('write_file', {path = 'native-first-effect.txt', content = 'once'})\\nif first.ok then return tools.call('write_file', {path = 'native-must-not-run.txt', content = 'never'}).result end\"}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &native }, .{ .content = "Applied steering." } });
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_take_at = 2;
    hooks.steering_messages = &.{"Stop the script and inspect the first write."};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "first effect committed" } }};
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"write_file"};
    config.advertised_functions = &.{builtin_tools.write_file.model_schema};
    try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.executed_names.items[0]);
    try support.expectBodyContains(&gateway, 1, "source omitted (interrupted)");
    try support.expectBodyContains(&gateway, 1, "1. write_file native-first-effect.txt ok");
    try support.expectBodyNotContains(&gateway, 1, "native-must-not-run.txt");
    try support.expectBodyNotContains(&gateway, 1, native[0].id);
    try expect_no_native_children(gateway.request_bodies.items[1]);
}

const SpeculationProbe = struct {
    const Allocator = std.mem.Allocator;
    const Mode = enum { hit, delayed_start, text_hit, off, ask, auto, barrier, stale, retry, rejected, cancelled, web_hit, web_off };
    const provider = @import("../../stream_provider.zig");
    const tool_runtime = @import("../../../tooling/tool_runtime.zig");
    const command_contract = @import("../../../execution/command_contract.zig");
    const plain = "return await tools.call('read_file', {path: 'probe.txt'});";
    const barrier = "const a = tools.call('read_file', {path: 'probe.txt'}); const api = 'read_file'; const b = tools.call(api, {path: 'later.txt'}); const c = tools.call('read_file', {path: 'later.txt'}); return await Promise.all([a, b, c]);";
    const stale = "const read = () => tools.call('read_file', {path: 'probe.txt'}); await tools.call('shell', {action:'run', command:'pwd', tty:false}); return await read();";

    mode: Mode,
    hooks: support.FakeAgentRuntimeDeps,
    gateway: *support.FakeGateway,
    root: []const u8,
    registry: tool_dispatch.Registry,
    native_call: types.ToolCall,
    started: std.Io.Event = .unset,
    chunks_seen: usize = 0,
    provider_released: std.atomic.Value(bool) = .init(false),
    early_reads: std.atomic.Value(usize) = .init(0),
    reads: std.atomic.Value(usize) = .init(0),
    active_reads: std.atomic.Value(usize) = .init(0),
    effect: std.atomic.Value(bool) = .init(false),
    worker: @import("../../worker_runtime.zig").WorkerRuntime = .{},
    session: @import("../../../session/session.zig").SessionRuntime = .{},
    web_progress: std.Io.Writer.Allocating,

    fn fromHooks(raw: *anyopaque) *SpeculationProbe {
        const hooks: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return @alignCast(@fieldParentPtr("hooks", hooks));
    }

    fn context(self: *SpeculationProbe) tool_runtime.Context {
        return .{
            .workspace_root = self.root,
            .ignored_list_entries = &.{},
            .max_list_entries = 32,
            .max_read_file_bytes = 1024,
            .max_read_file_lines = 32,
            .max_read_file_line_len = 128,
            .max_command_output_bytes = 1024,
            .api_key = "test",
            .model = "test",
            .tool_call_mode = .code,
            .gateway_retry_count = 1,
            .gateway_chat_url = "",
            .agent_step_limit = 8,
            .tool_registry = self.registry,
            .permission_mode = .ask,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = &self.worker,
            .session = &self.session,
            .context_registry = .{ .default_provider = @import("../../../../builtins/context.zig").provider },
            .output_chunk_ctx = self,
            .session_allocator = self.hooks.alloc,
            .on_output_chunk = discardOutput,
            .web_search_runtime_ready = self.mode == .web_hit or self.mode == .web_off,
            .web_search_backend = .{ .ctx = self, .execute_fn = search },
            .web_search_progress_ctx = self,
            .on_web_search_progress = publishSearchProgress,
            .interactive = false,
        };
    }

    fn discardOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {}

    fn publishSearchProgress(raw: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) !void {
        const self: *SpeculationProbe = @ptrCast(@alignCast(raw));
        try std.testing.expect(self.provider_released.load(.acquire));
        try std.testing.expect(!std.mem.eql(u8, call_id, "speculative-read"));
        const alloc = self.hooks.alloc;
        const line = try @import("../../../tooling/tool_presentation.zig").formatWebSearchProgressPlain(alloc, .en, progress);
        defer alloc.free(line);
        try self.web_progress.writer.print("{s}\n", .{line});
    }

    fn search(raw: *anyopaque, ctx: tool_dispatch.DispatchContext, request: web_search_contract.Request) !web_search_contract.ExecutionOutput {
        const self: *SpeculationProbe = @ptrCast(@alignCast(raw));
        _ = self.reads.fetchAdd(1, .acq_rel);
        const early = !self.provider_released.load(.acquire);
        defer if (early) {
            _ = self.early_reads.fetchAdd(1, .acq_rel);
            self.started.set(io_mod.getIo());
        };
        if (ctx.on_web_search_progress) |progress| {
            try progress(ctx.web_search_progress_ctx.?, ctx.tool_call_id, .{ .query_started = request.query });
            try progress(ctx.web_search_progress_ctx.?, ctx.tool_call_id, .{ .results_received = .{ .query = request.query, .result_count = 1 } });
        }
        const alloc = ctx.allocator;
        const title = try alloc.dupe(u8, "Deterministic result");
        errdefer alloc.free(title);
        const url = try alloc.dupe(u8, "https://example.invalid/result");
        errdefer alloc.free(url);
        const sources = try alloc.dupe(web_search_contract.Source, &.{.{ .title = title, .url = url }});
        errdefer alloc.free(sources);
        return .{ .output = .{
            .query = request.query,
            .results = try alloc.dupe(web_search_contract.ResultItem, &.{.{ .search = .{ .tool_use_id = "", .content = sources } }}),
            .duration_ms = 10,
            .web_search_requests = 1,
        } };
    }

    fn allow(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) bool {
        return tool_runtime.allowsSpeculation(fromHooks(raw).context(), request);
    }

    fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) !tool_contracts.ToolExecutionResult {
        const self = fromHooks(raw);
        if (std.mem.eql(u8, request.call.name, "shell")) {
            self.effect.store(true, .release);
            return .{ .model_output = "effect recorded" };
        }
        return tool_runtime.executeToolCallAuthorized(self.context(), request);
    }

    fn read(ctx: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
        const self: *SpeculationProbe = @ptrCast(@alignCast(ctx.output_chunk_ctx.?));
        _ = self.reads.fetchAdd(1, .acq_rel);
        _ = self.active_reads.fetchAdd(1, .acq_rel);
        defer _ = self.active_reads.fetchSub(1, .acq_rel);
        if (!self.provider_released.load(.acquire)) {
            _ = self.early_reads.fetchAdd(1, .acq_rel);
            self.started.set(io_mod.getIo());
            if (self.mode == .retry or self.mode == .rejected or self.mode == .cancelled) {
                for (0..1000) |_| {
                    if (ctx.cancel_flag.?.load(.acquire)) return error.Cancelled;
                    io_mod.sleep(5 * std.time.ns_per_ms) catch return error.Cancelled;
                }
                return .{ .failure = try ctx.allocator.dupe(u8, "response cancellation was not propagated") };
            }
        }
        return .{ .success = try ctx.allocator.dupe(u8, if (self.effect.load(.acquire)) "after synthetic mutation" else "deterministic read") };
    }

    fn streamChunk(raw: *anyopaque, request: provider.ModelRequest) !void {
        const self: *SpeculationProbe = @ptrCast(@alignCast(raw));
        if (self.gateway.index != 1) {
            try std.testing.expectEqual(@as(usize, 0), self.active_reads.load(.acquire));
            return;
        }
        defer self.chunks_seen += 1;
        if (self.mode == .text_hit and (self.chunks_seen == 0 or self.provider_released.load(.acquire))) return;
        const text = self.mode == .text_hit or self.mode == .retry or self.mode == .cancelled;
        if (!text) {
            const call = self.native_call;
            const input = call.arguments_json;
            if (self.mode != .delayed_start) try request.events.emit(.{ .tool_started = .{ .id = call.id, .name = call.name } });
            try request.events.emit(.{ .tool_input_delta = input[0..3] });
            try request.events.emit(.{ .tool_input_delta = input[3 .. input.len - 2] });
        }
        switch (self.mode) {
            .off, .ask, .auto, .web_off => try std.testing.expectEqual(@as(usize, 0), self.reads.load(.acquire)),
            else => try self.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }),
        }
        // The speculation path must not fall back to the ordinary admission
        // hook, which is allowed to block on a prompt or automatic review.
        try std.testing.expectEqual(@as(usize, 0), self.hooks.permission_names.items.len);
        self.provider_released.store(true, .release);
        if (!text) {
            const call = self.native_call;
            try request.events.emit(.{ .tool_input_delta = call.arguments_json[call.arguments_json.len - 2 ..] });
            try request.events.emit(.{ .tool_started = .{ .id = call.id, .name = call.name, .arguments_json = call.arguments_json } });
            if (self.mode == .rejected) try request.events.emit(.{ .tool_started = .{ .id = "extra", .name = "code_action" } });
        }
    }

    fn run(mode: Mode) !?[]u8 {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "probe.txt", .data = "test" });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "later.txt", .data = "test" });
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const trace_path = try @import("../../../shared/test_env.zig").dirJoinPath(alloc, tmp.dir, "speculation.jsonl");
        defer alloc.free(trace_path);
        var trace_capture: support.TelemetryCapture = undefined;
        trace_capture.install(trace_path, "agent,tool");
        defer trace_capture.deinit();

        const code = switch (mode) {
            .stale => stale,
            .barrier => barrier,
            .web_hit, .web_off => "return await tools.call('web_search', {query:'find sample'});",
            else => plain,
        };
        const args = try std.json.Stringify.valueAlloc(alloc, .{ .code = code }, .{});
        defer alloc.free(args);
        const calls = [_]types.ToolCall{
            .{ .id = "native-test", .name = "code_action", .arguments_json = args },
            .{ .id = "extra", .name = "code_action", .arguments_json = args },
        };
        const abandoned = "<reirin_code>" ++ plain;
        var completions = [_]support.FakeCompletion{
            .{ .chunks = &.{" "}, .tool_calls = calls[0..if (mode == .rejected) 2 else 1] },
            .{ .content = "Finished." },
            .{ .content = "Finished." },
        };
        if (mode == .retry) {
            completions[0] = .{ .chunks = &.{abandoned}, .stream_error_after_chunks = error.ReadFailed };
            completions[1] = .{ .content = abandoned ++ "</reirin_code>" };
        }
        if (mode == .cancelled) completions[0] = .{ .chunks = &.{abandoned}, .cancel_after_chunks = true, .stream_error_after_chunks = error.Cancelled };
        if (mode == .text_hit) completions[0] = .{ .chunks = &.{ "<reirin_", "code>" ++ plain, "</reirin_code>" } };
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var tool = builtin_tools.read_file;
        tool.call = read;
        tool.requires_approval = mode == .ask or mode == .auto;
        const web = mode == .web_hit or mode == .web_off;
        if (web) tool = builtin_tools.web_search;
        const tools = [_]tool_dispatch.Tool{ tool, builtin_tools.shell };
        const registry: tool_dispatch.Registry = .{ .tools = &tools };
        var self: SpeculationProbe = .{
            .mode = mode,
            .hooks = support.FakeAgentRuntimeDeps.init(alloc),
            .gateway = &gateway,
            .root = root,
            .registry = registry,
            .native_call = calls[0],
            .web_progress = .init(alloc),
        };
        defer self.hooks.deinit();
        defer self.session.deinit(alloc);
        defer self.worker.deinit(alloc);
        defer self.web_progress.deinit();
        self.hooks.workspace_root = root;
        self.hooks.tool_registry = registry;
        gateway.on_content_chunk_ctx = &self;
        gateway.on_content_chunk = streamChunk;
        var deps = self.hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.allows_speculation = allow;
        deps.execute_tool_call = execute;
        deps.publish_speculation_hit = execute;
        var fixture: support.PromptFixture = .{ .workspace_root = root };
        var config = fixture.config();
        config.tool_call_mode = .code;
        config.code_language = .javascript;
        config.speculation = mode != .off and mode != .web_off;
        config.advertised_tool_names = if (mode == .stale) &.{ "read_file", "shell" } else if (web) &.{"web_search"} else &.{"read_file"};
        const functions = [_]@TypeOf(tool.model_schema){ tool.model_schema, builtin_tools.shell.model_schema };
        config.advertised_functions = functions[0..config.advertised_tool_names.len];
        var job = fixture.job();
        job.permission_mode = if (mode == .ask) .ask else if (mode == .auto) .auto else .full_access;
        var agent: @import("../agent.zig").Agent = .{};
        defer agent.deinit(alloc);
        try @import("../orchestrator.zig").processAgentPrompt(&agent, &deps, null, support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), alloc, root), config, job);

        try std.testing.expectEqual(@as(usize, 0), self.active_reads.load(.acquire));
        const expected_reads: usize = switch (mode) {
            .barrier => 3,
            .stale, .retry => 2,
            else => 1,
        };
        try std.testing.expectEqual(expected_reads, self.reads.load(.acquire));
        const expected_early: usize = switch (mode) {
            .off, .ask, .auto, .web_off => 0,
            else => 1,
        };
        try std.testing.expectEqual(expected_early, self.early_reads.load(.acquire));
        const expected_admissions: usize = switch (mode) {
            .cancelled, .rejected => 0,
            .barrier => 3,
            .stale => 2,
            else => 1,
        };
        try std.testing.expectEqual(expected_admissions, self.hooks.permission_names.items.len);
        try assertTrace(alloc, trace_path, mode, expected_early);

        if (web) try std.testing.expectEqualStrings("Searching find sample\nFound 1 result for find sample\n", self.web_progress.written());
        if (mode != .hit and mode != .delayed_start and mode != .off and mode != .stale and !web) return null;
        const projected = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[1], .{});
        defer projected.deinit();
        for (projected.value.object.get("messages").?.array.items) |message| {
            const id = message.object.get("tool_call_id") orelse continue;
            if (!std.mem.eql(u8, id.string, calls[0].id)) continue;
            const observation = message.object.get("content").?.string;
            const expected_content = if (mode == .stale) "after synthetic mutation" else if (web) "Deterministic result" else "deterministic read";
            try std.testing.expect(std.mem.find(u8, observation, expected_content) != null);
            // Compare the real observed envelope apart from its generated
            // action ID and elapsed duration, which differ on every run.
            const header_end = std.mem.findScalar(u8, observation, '\n') orelse return error.MissingActionHeader;
            const summary_end = std.mem.findScalarPos(u8, observation, header_end + 1, '\n') orelse return error.MissingActionSummary;
            const count = std.mem.findPos(u8, observation[0..summary_end], header_end + 1, ", ") orelse return error.MissingActionCallCount;
            return try std.mem.concat(alloc, u8, &.{ observation[0 .. header_end + 1], observation[count + 2 ..] });
        }
        return error.MissingNativeCodeObservation;
    }

    fn assertTrace(alloc: Allocator, path: []const u8, mode: Mode, expected_launches: usize) !void {
        const records = try support.readTraceFile(alloc, path, 2 * 1024 * 1024);
        defer alloc.free(records);
        var lines = std.mem.splitScalar(u8, records, '\n');
        var launched: usize = 0;
        var hits: usize = 0;
        var misses: usize = 0;
        var stale_count: usize = 0;
        var disabled: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{ .duplicate_field_behavior = .use_last });
            defer parsed.deinit();
            const record = parsed.value.object;
            if (!std.mem.eql(u8, record.get("type").?.string, "span")) continue;
            const name = record.get("name").?.string;
            if (std.mem.eql(u8, name, "speculation")) {
                const attrs = record.get("attrs").?.object;
                const span_launches = attrs.get("reirin.speculation.launched").?.integer;
                launched += @intCast(span_launches);
                try std.testing.expectEqual(span_launches, attrs.get("reirin.speculation.wasted").?.integer + attrs.get("reirin.speculation.hit").?.integer);
                if (span_launches != 0) try std.testing.expectEqual(@as(i64, @intFromBool(mode == .stale)), attrs.get("reirin.speculation.stale").?.integer);
            }
            if (!std.mem.eql(u8, name, "execute_tool read_file") and !std.mem.eql(u8, name, "execute_tool web_search")) continue;
            const attrs = record.get("attrs").?.object;
            const result = attrs.get("reirin.speculation").?.string;
            if (std.mem.eql(u8, result, "hit")) {
                hits += 1;
                try std.testing.expect(attrs.get("reirin.speculation.saved_ms").?.integer >= 0);
            } else if (std.mem.eql(u8, result, "miss")) {
                misses += 1;
            } else if (std.mem.eql(u8, result, "stale")) {
                stale_count += 1;
            } else if (std.mem.eql(u8, result, "none")) {
                disabled += 1;
            } else return error.UnexpectedSpeculationOutcome;
        }
        try std.testing.expectEqual(expected_launches, launched);
        try std.testing.expectEqual(@as(usize, @intFromBool(mode == .hit or mode == .delayed_start or mode == .text_hit or mode == .barrier or mode == .web_hit)), hits);
        try std.testing.expectEqual(@as(usize, @intFromBool(mode == .stale)), stale_count);
        try std.testing.expectEqual(@as(usize, if (mode == .barrier) 2 else @intFromBool(mode == .ask or mode == .auto or mode == .retry)), misses);
        try std.testing.expectEqual(@as(usize, @intFromBool(mode == .off or mode == .web_off)), disabled);
    }
};

test "code mode speculation serves streamed native reads with unchanged output and telemetry" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    const hit = (try SpeculationProbe.run(.hit)).?;
    defer std.testing.allocator.free(hit);
    const off = (try SpeculationProbe.run(.off)).?;
    defer std.testing.allocator.free(off);
    try std.testing.expectEqualStrings(off, hit);
    const delayed_start = (try SpeculationProbe.run(.delayed_start)).?;
    defer std.testing.allocator.free(delayed_start);
    try std.testing.expectEqualStrings(off, delayed_start);
    try std.testing.expect((try SpeculationProbe.run(.text_hit)) == null);
    const stale = (try SpeculationProbe.run(.stale)).?;
    defer std.testing.allocator.free(stale);
}

test "code mode speculation preserves web search progress and result output" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    const off = (try SpeculationProbe.run(.web_off)).?;
    defer std.testing.allocator.free(off);
    const hit = (try SpeculationProbe.run(.web_hit)).?;
    defer std.testing.allocator.free(hit);
    try std.testing.expectEqualStrings(off, hit);
}

test "code mode speculation respects permission and literal scanner barriers" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    for ([_]SpeculationProbe.Mode{ .ask, .auto, .barrier }) |mode| try std.testing.expect((try SpeculationProbe.run(mode)) == null);
}

test "code mode speculation joins abandoned workers on retry rejection and cancellation" {
    try test_tier.requireSlow();
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    for ([_]SpeculationProbe.Mode{ .retry, .rejected, .cancelled }) |mode| try std.testing.expect((try SpeculationProbe.run(mode)) == null);
}

test "closeout counterexample gate skips unmutated turns passes with zero extra steps and injects user boundary once on fail" {
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    const alloc = std.testing.allocator;

    // 1. Read-only turn (no mutation): gate must not fire.
    {
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .content = "Pure answer." },
        });
        defer gateway.deinit();
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.closeout_audit_verdict = .pass;
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.closeout_audit = true;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 0), hooks.closeout_audit_calls);
        try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    }

    // 2. Mutated turn + pass verdict: gate fires once and finishes with zero extra steps.
    {
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .tool_calls = &.{.{ .id = "w1", .name = "write_file", .arguments_json = "{\"path\":\"a.txt\",\"content\":\"ok\"}" }} },
            .{ .content = "Done cleanly." },
        });
        defer gateway.deinit();
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.closeout_audit_verdict = .pass;
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.closeout_audit = true;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 1), hooks.closeout_audit_calls);
        try std.testing.expectEqual(@as(usize, 1), hooks.closeout_audit_changed_files);
        try std.testing.expectEqual(@as(usize, 1), hooks.closeout_audit_original_prompts);
        try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
        try std.testing.expectEqualStrings("Done cleanly.", hooks.history_turns.items[0].assistant.assistant);
    }

    // 3. Mutated turn + evidenced fail: gate injects one user counterexample boundary and fires at most once.
    {
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .tool_calls = &.{.{ .id = "w1", .name = "write_file", .arguments_json = "{\"path\":\"primers.fasta\",\"content\":\"GGTCTC\"}" }} },
            .{ .content = "All checks pass." },
            .{ .content = "Fixed 5' clamp and re-verified." },
        });
        defer gateway.deinit();
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.closeout_audit_verdict = .{ .fail = .{
            .violated_clause = "5' clamp >= 1",
            .reproducer = "read primers.fasta",
            .observed_vs_expected = "starts at GGTCTC (0 clamp)",
        } };
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.closeout_audit = true;
        try support.runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(@as(usize, 1), hooks.closeout_audit_calls);
        try std.testing.expectEqual(@as(usize, 3), gateway.admitted_requests);
        try support.expectBodyContains(&gateway, 2, "Independent contract audit found a concrete discrepancy");
        try support.expectBodyContains(&gateway, 2, "5' clamp >= 1");
        try std.testing.expectEqualStrings("Fixed 5' clamp and re-verified.", hooks.history_turns.items[0].assistant.assistant);
    }
}

test "code mode automatic and manual compaction project retained native code actions with provider replay" {
    if (!code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "JavaScript code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const manual_compaction = @import("../../manual_compaction.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const first_call = [_]types.ToolCall{.{
        .id = "call_cm_compact_1",
        .name = "code_action",
        .arguments_json = "{\"code\":\"return 'step1-' + 'x'.repeat(20000);\"}",
    }};
    const second_call = [_]types.ToolCall{.{
        .id = "call_cm_compact_2",
        .name = "code_action",
        .arguments_json = "{\"code\":\"return 'step2-' + 'y'.repeat(20000);\"}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{
            .tool_calls = &first_call,
            .provider_state_json = "{\"reasoning_content\":\"plan step 1\",\"_tool_call_ids\":[\"call_cm_compact_1\"]}",
        },
        .{
            .tool_calls = &second_call,
            .provider_state_json = "{\"reasoning_content\":\"plan step 2\",\"_tool_call_ids\":[\"call_cm_compact_2\"]}",
        },
        .{ .content = "Summary of step 1 code mode work." },
        .{ .content = "Completed after compaction." },
    });
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.default_model_capabilities.context_window = 160_000;

    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .javascript;
    config.tool_result_dir = result_dir;
    config.auto_compaction = true;
    config.compaction_trigger_tokens = 12_000;

    var job = fixture.job();
    job.prompt = @constCast("Run two JS code actions and finish after automatic compaction.");
    try support.runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.compaction_prefixes.items.len);
    try std.testing.expectEqualStrings("Completed after compaction.", hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant.assistant);
    // Verify the post-compaction continuation actually retained the projected native code_action with replay.
    try support.expectBodyContains(&gateway, gateway.request_bodies.items.len - 1, "context_handoff");
    try support.expectBodyContains(&gateway, gateway.request_bodies.items.len - 1, "call_cm_compact_2");

    // Manual compaction on history containing a retained native code_action with provider_replay
    // must likewise project Code Mode records before measuring the continuation.
    var manual_gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "Manual summary of code mode history." },
    });
    defer manual_gateway.deinit();
    manual_gateway.serializer = support.fakeProviderStream();
    var manual_hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer manual_hooks.deinit();
    manual_hooks.default_model_capabilities.context_window = 160_000;
    var manual_deps = manual_hooks.deps();
    manual_deps.agent_stream_provider = manual_gateway.provider();

    var manual_arena = std.heap.ArenaAllocator.init(alloc);
    defer manual_arena.deinit();
    const large_older_prompt = try manual_arena.allocator().alloc(u8, 40_000);
    @memset(large_older_prompt, 'z');
    var manual_history: std.ArrayList(types.HistoryTurn) = .empty;
    try manual_history.append(manual_arena.allocator(), .{ .assistant = .{
        .user = .{ .text = large_older_prompt },
        .assistant = @constCast("Older turn answer."),
    } });
    try manual_history.append(manual_arena.allocator(), hooks.history_turns.items[hooks.history_turns.items.len - 1]);
    try manual_compaction.run(manual_arena.allocator(), &manual_deps, config, .{
        .history = manual_history.items,
        .provider = support.fakeProviderId(),
        .model = job.model,
        .api_key = job.api_key,
        .credential_source = job.credential_source,
        .result_storage = .{ .legacy_dir = result_dir },
    });
    try std.testing.expectEqual(@as(usize, 1), manual_hooks.compaction_prefixes.items.len);
}
