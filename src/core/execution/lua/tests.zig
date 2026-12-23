const std = @import("std");
const test_tier = @import("test_tier");
const lua = @import("runner.zig");
const native = @import("native.zig");
const Kernel = lua.Kernel;
const alloc = std.testing.allocator;

const Call = struct { name: []const u8, args: ?[]const u8 = null };

fn expect_json_value(expected: std.json.Value, actual: std.json.Value) anyerror!void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .null => {},
        .bool => |value| try std.testing.expectEqual(value, actual.bool),
        .integer => |value| try std.testing.expectEqual(value, actual.integer),
        .float => |value| try std.testing.expectEqual(value, actual.float),
        .number_string => |value| try std.testing.expectEqualStrings(value, actual.number_string),
        .string => |value| try std.testing.expectEqualStrings(value, actual.string),
        .array => |items| {
            try std.testing.expectEqual(items.items.len, actual.array.items.len);
            for (items.items, actual.array.items) |expected_item, actual_item| {
                try expect_json_value(expected_item, actual_item);
            }
        },
        .object => |object| {
            try std.testing.expectEqual(object.count(), actual.object.count());
            var iter = object.iterator();
            while (iter.next()) |entry| {
                const value = actual.object.get(entry.key_ptr.*) orelse return error.MissingJsonKey;
                try expect_json_value(entry.value_ptr.*, value);
            }
        },
    }
}

fn expect_json(expected: []const u8, actual: []const u8) !void {
    const expected_json = try std.json.parseFromSlice(std.json.Value, alloc, expected, .{});
    defer expected_json.deinit();
    const actual_json = try std.json.parseFromSlice(std.json.Value, alloc, actual, .{});
    defer actual_json.deinit();
    try expect_json_value(expected_json.value, actual_json.value);
}

fn expect_pending(runner: *Kernel, expected: []const Call) !void {
    const result = runner.poll();
    try std.testing.expect(result == .pending);
    try std.testing.expectEqual(expected.len, result.pending.len);
    for (expected, result.pending) |call, actual| {
        try std.testing.expectEqualStrings(call.name, actual.name);
        if (call.args) |args| try expect_json(args, actual.args_json);
    }
}

fn expect_finished(runner: *Kernel, observation: []const u8, logs: ?[]const u8) !void {
    const result = runner.poll();
    try std.testing.expect(result == .finished);
    try expect_json(observation, result.finished.observation);
    if (logs) |text| try std.testing.expectEqualStrings(text, result.finished.logs);
}

fn expect_failed(runner: *Kernel, contains: []const u8, logs: ?[]const u8) !void {
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, contains) != null);
    if (logs) |text| try std.testing.expectEqualStrings(text, result.failed.logs);
}

fn expect_action(runner: *Kernel, source: []const u8, observation: []const u8) !void {
    try runner.begin(alloc, source);
    try expect_finished(runner, observation, null);
}

fn expect_observation(source: []const u8, expected: []const u8) !void {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try expect_action(&runner, source, expected);
}

fn expect_failure(source: []const u8, contains: ?[]const u8) !void {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, source);
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    if (contains) |text| try std.testing.expect(std.mem.find(u8, result.failed.message, text) != null);
    try std.testing.expect(runner.poll() == .failed);
}

const CancelAfterHook = struct {
    flag: *std.atomic.Value(bool),
    observation: native.TestCancelObservation,
    wait_error: ?anyerror = null,

    fn run(self: *@This()) void {
        self.observation.observed.waitTimeout(std.testing.io, .{
            .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        }) catch |err| {
            self.wait_error = err;
        };
        self.flag.store(true, .release);
        self.observation.cancel_published.set(std.testing.io);
    }
};

/// Cancels once the shared cancel callback has been consulted `callbacks_remaining` times
/// (poll entry, optional protected-call entries, then the instruction hook inside the loop).
fn expect_cancelled_by_hook(source: []const u8, callbacks_remaining: usize) !void {
    var flag = std.atomic.Value(bool).init(false);
    var runner = try Kernel.init(alloc, &flag);
    defer runner.deinit();
    try runner.begin(alloc, source);
    var cancel: CancelAfterHook = .{ .flag = &flag, .observation = .{ .callbacks_remaining = callbacks_remaining } };
    native.TestCancelObservation.active = &cancel.observation;
    defer native.TestCancelObservation.active = null;
    const result = result: {
        const thread = try std.Thread.spawn(.{}, CancelAfterHook.run, .{&cancel});
        defer thread.join();
        break :result runner.poll();
    };
    if (cancel.wait_error) |err| return err;
    if (cancel.observation.wait_error) |err| return err;
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Lua action cancelled", result.failed.message);
}

test "lua sequential tool calls preserve locals and never replay effects" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local count = 1
        \\print("before")
        \\local first = tools.call("read_file", {path = "README.md"})
        \\count = count + 1
        \\print("between", first.path)
        \\local second = tools.call("write_file", {path = first.path, content = count})
        \\return {count = count, first = first, second = second}
    );
    for (0..4) |_| try expect_pending(&runner, &.{.{ .name = "read_file", .args = "{\"path\":\"README.md\"}" }});
    try runner.@"resume"(&.{"{\"ok\":true,\"path\":\"out.txt\"}"});
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{"{}"}));
    try expect_pending(&runner, &.{.{ .name = "write_file", .args = "{\"path\":\"out.txt\",\"content\":2}" }});
    try runner.@"resume"(&.{"{\"ok\":false,\"error\":\"denied\"}"});
    try expect_finished(
        &runner,
        "{\"count\":2,\"first\":{\"ok\":true,\"path\":\"out.txt\"},\"second\":{\"ok\":false,\"error\":\"denied\"}}",
        "before\nbetween out.txt\n",
    );
}

test "lua globals state and closures persist across actions while locals and logs reset" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\assert(next(state) == nil)
        \\secret = 42
        \\table.secret = 9
        \\state.n = 7
        \\state.fn = function(value) return value + 1 end
        \\state.self = state
        \\state.big = string.rep("x", 300000)
        \\local hidden = 3
        \\saved = function(value) return value + hidden end
        \\print("one")
        \\return secret
    );
    try expect_finished(&kernel, "42", "one\n");
    try kernel.begin(alloc, "return {secret, table.secret, state.n, hidden == nil, saved(4), state.fn(6), state.self == state, #state.big}");
    try expect_finished(&kernel, "[42,9,7,true,7,7,true,300000]", "");
    try expect_action(&kernel, "state = 3; return state", "3");
    try expect_action(&kernel, "return state", "3");
    try expect_action(&kernel, "state = nil; return 1", "1");
    try expect_action(&kernel, "return state == nil", "true");

    var fresh = try Kernel.init(alloc, null);
    defer fresh.deinit();
    try expect_action(&fresh, "return secret == nil and table.secret == nil and next(state) == nil", "true");
}

test "lua earlier and partial mutations survive a failed action" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try expect_action(&kernel, "state.previous = 7; persistent = {value = 1}; return 1", "1");
    try kernel.begin(alloc, "state.partial = 9; persistent.value = 2; print('before'); error('broken')");
    try expect_failed(&kernel, "broken", "before\n");
    try std.testing.expect(!kernel.lost());
    try expect_action(&kernel, "return {state.previous, state.partial, persistent.value}", "[7,9,2]");
}

test "lua begin rejects a busy action without replacing it" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "state.value = 7; return tools.call('first', {})");
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "state.value = 99"));
    try expect_pending(&kernel, &.{.{ .name = "first" }});
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "state.value = 99"));
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "state.value = 99"));
    try std.testing.expect(kernel.poll() == .finished);
    try expect_action(&kernel, "return state.value", "7");
}

test "lua cancellation before evaluation prevents source effects and resets for the next action" {
    var flag = std.atomic.Value(bool).init(false);
    var runner = try Kernel.init(alloc, &flag);
    defer runner.deinit();
    try runner.begin(alloc, "print('started'); tools.call('effect', {}); return 1");
    flag.store(true, .release);
    try expect_failed(&runner, "Lua action cancelled", "");
    flag.store(false, .release);
    try expect_failed(&runner, "Lua action cancelled", null);
    try std.testing.expect(!runner.lost());
    try expect_action(&runner, "return 7", "7");
}

test "lua cancellation after a resume or a pending poll stops before further effects" {
    var flag = std.atomic.Value(bool).init(false);
    var runner = try Kernel.init(alloc, &flag);
    defer runner.deinit();
    try runner.begin(alloc,
        \\print("before")
        \\local result = tools.call("first", {})
        \\local value = result.value; print("continued")
        \\tools.call("second", {value = result.value})
        \\return 1
    );
    try expect_pending(&runner, &.{.{ .name = "first" }});
    try runner.@"resume"(&.{"{\"value\":7}"});
    flag.store(true, .release);
    try expect_failed(&runner, "Lua action cancelled", "before\n");

    flag.store(false, .release);
    try runner.begin(alloc, "print('before'); tools.call('first', {}); tools.call('second', {})");
    // Unforced calls share one lazy batch.
    try expect_pending(&runner, &.{ .{ .name = "first" }, .{ .name = "second" } });
    flag.store(true, .release);
    try expect_failed(&runner, "Lua action cancelled", "before\n");
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{"{}"}));
}

test "lua cancellation interrupts active computation and cannot be swallowed by callbacks or error handlers" {
    // Poll entry, then the instruction hook inside the loop.
    try expect_cancelled_by_hook("while true do end", 2);
    // Poll entry and safe_xpcall precede the first instruction hook, which runs inside the gsub callback.
    try expect_cancelled_by_hook(
        \\xpcall(function()
        \\    string.gsub("x", "x", function() while true do end end)
        \\end, function() while true do end end)
    , 3);
}

test "lua sandbox exposes no host capabilities" {
    try expect_observation(
        \\for _, name in ipairs({"dofile", "loadfile", "load", "require", "collectgarbage",
        \\    "os", "io", "package", "debug", "coroutine"}) do
        \\    if _G[name] ~= nil then return false end
        \\end
        \\return string.dump == nil and math.randomseed == nil
    , "true");
    try expect_failure("return dofile('/etc/passwd')", null);
    try expect_failure("return load('return 1')()", null);
    try expect_failure("return require('io')", null);
}

test "lua malformed source and runtime errors fail with prior logs" {
    try expect_failure("local =", null);
    try expect_failure("return unknown.field", null);
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "print('before'); error('explicit failure')");
    try expect_failed(&runner, "explicit failure", "before\n");
}

test "lua JSON markers empty containers and numeric keys keep their shape" {
    const cases = [_][2][]const u8{
        .{ "return json.null", "null" },
        .{ "return {}", "{}" },
        .{ "return json.array({})", "[]" },
        .{ "return json.object({})", "{}" },
        .{ "return {missing = nil, retained = json.null, values = {1, json.null, 3}}", "{\"retained\":null,\"values\":[1,null,3]}" },
        .{ "return json.decode('[null,{},[],{\"a\":[],\"b\":{},\"c\":null}]')", "[null,{},[],{\"a\":[],\"b\":{},\"c\":null}]" },
        .{ "return json.decode(json.encode({object = json.object({}), array = json.array({})}))", "{\"object\":{},\"array\":[]}" },
        .{ "return {[2] = 'sparse'}", "{\"2\":\"sparse\"}" },
        .{ "return {[1] = 'array', name = 'mixed'}", "{\"1\":\"array\",\"name\":\"mixed\"}" },
        .{ "return {[0] = 1}", "{\"0\":1}" },
        .{ "return {[1.5] = 1}", "{\"1.5\":1}" },
        .{ "return json.object({1})", "{\"1\":1}" },
        .{ "return json.object({['1'] = 7, ['λ'] = 9})", "{\"1\":7,\"λ\":9}" },
    };
    for (cases) |case| try expect_observation(case[0], case[1]);
    try expect_failure("return {[1] = 'numeric', ['1'] = 'string'}", "JSON object key collision");
    try expect_failure("return json.object({[1] = 'numeric', ['1'] = 'string'})", "JSON object key collision");
    try expect_failure("tools.call('effect', {[1] = 'numeric', ['1'] = 'string'})", "JSON object key collision");
}

test "lua JSON numbers strings and escapes round trip without loss" {
    try expect_observation("return {1, 1.0, 9007199254740993, -2.0, 1.5}", "[1,1.0,9007199254740993,-2.0,1.5]");
    try expect_observation("return json.decode(json.encode(json.decode('[1,1.0,9007199254740993,-2.0,1e30]')))", "[1,1.0,9007199254740993,-2.0,1e30]");
    try expect_observation(
        \\local values = json.decode("[9223372036854775807,-9223372036854775808,9223372036854775808,-9223372036854775809]")
        \\return {math.type(values[1]), math.type(values[2]), math.type(values[3]), math.type(values[4]),
        \\    values[1], values[2], values[3] == 9223372036854775808.0, values[4] == -9223372036854775808.0}
    , "[\"integer\",\"integer\",\"float\",\"float\",9223372036854775807,-9223372036854775808,true,true]");
    try expect_observation(
        \\return {"quote:\" slash:\\", "\n\r\t\b\f\0", "λ😀", json.decode('"\\u03bb\\ud83d\\ude00"')}
    , "[\"quote:\\\" slash:\\\\\",\"\\n\\r\\t\\b\\f\\u0000\",\"λ😀\",\"λ😀\"]");
    try expect_observation("return json.decode(json.encode({['a\\0b'] = 'x\\0y'}))", "{\"a\\u0000b\":\"x\\u0000y\"}");
}

test "lua serialization ignores metamethods without executing effects" {
    try expect_observation(
        \\local meta = {
        \\    __tojson = function() error("tojson invoked") end,
        \\    __pairs = function() error("pairs invoked") end,
        \\    __index = function() error("index invoked") end,
        \\    __len = function() error("len invoked") end,
        \\}
        \\return {setmetatable({value = 7}, meta), setmetatable({1, 2}, meta), setmetatable({}, meta)}
    , "[{\"value\":7},[1,2],{}]");
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local args = setmetatable({value = 7}, {
        \\    __tojson = function() tools.call("unexpected", {}); return {} end,
        \\    __pairs = function() error("pairs invoked") end,
        \\})
        \\return tools.call("expected", args)
    );
    try expect_pending(&runner, &.{.{ .name = "expected", .args = "{\"value\":7}" }});
    try runner.@"resume"(&.{"{}"});
    try expect_finished(&runner, "{}", null);
}

test "lua JSON encoding and decoding reject invalid input" {
    const sources = [_][]const u8{
        "return 0/0",
        "return math.huge",
        "return function() end",
        "return {value = print}",
        "local t = {}; t.self = t; return t",
        "return {[false] = 1}",
        "return {[{}] = 1}",
        "return {[function() end] = 1}",
        "return {[math.huge] = 1}",
        "return -math.huge",
        "local a = {}; local b = {a}; a[1] = b; return a",
        "return json.array(1)",
        "return json.object(nil)",
        "return json.array({[0] = 1})",
        "return json.array({[1] = 1, [3] = 3})",
        "return json.array({[1] = 1, name = 'extra'})",
        "return json.encode({value = function() end})",
        "print(function() end)",
        "return json.decode('')",
        "return json.decode('[1,]')",
        "return json.decode('01')",
        "return json.decode('1 trailing')",
        "return json.decode('[NaN]')",
        "return json.decode('1e9999')",
        "return json.decode('\"\\\\uZZZZ\"')",
        "return json.decode('\"\\\\ud800\"')",
        "return json.decode('\"raw\\nnewline\"')",
        "return json.decode('{\"a\":1,}')",
        "return json.decode('bad')",
    };
    for (sources) |source| try expect_failure(source, null);
    try expect_observation("local shared = {value = 1}; return {shared, shared}", "[{\"value\":1},{\"value\":1}]");
}

test "lua tool request names and argument objects are validated" {
    const sources = [_][]const u8{
        "tools.call()",
        "tools.call(42, {})",
        "tools.call('', {})",
        "tools.call('a' .. string.char(0) .. 'b', {})",
        "tools.call(string.rep('x', 256), {})",
        "tools.call('effect')",
        "tools.call('effect', nil)",
        "tools.call('effect', 'args')",
        "tools.call('effect', json.null)",
        "tools.call('effect', {1})",
        "tools.call('effect', json.array({}))",
        "tools.call('effect', {value = function() end})",
        "local t = {}; t.self = t; tools.call('effect', t)",
    };
    for (sources) |source| try expect_failure(source, null);
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "return tools.call(string.rep('x', 255), json.object({}))");
    const name = [_]u8{'x'} ** 255;
    try expect_pending(&runner, &.{.{ .name = &name, .args = "{}" }});
    try runner.@"resume"(&.{"{\"ok\":true}"});
    try expect_finished(&runner, "{\"ok\":true}", null);
}

test "lua source byte limit accepts its boundary and rejects one byte more" {
    const source = try alloc.alloc(u8, lua.limits.source_bytes + 1);
    defer alloc.free(source);
    @memset(source, ' ');
    @memcpy(source[0..8], "return 1");
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try std.testing.expectError(error.SourceLimit, runner.begin(alloc, source));
    try runner.begin(alloc, source[0..lua.limits.source_bytes]);
    try expect_finished(&runner, "1", null);
}

const log_marker = "\n[logs truncated at 64 KiB]\n";

fn expect_truncated(runner: *Kernel, source: []const u8, observation: []const u8) !void {
    try runner.begin(alloc, source);
    const result = runner.poll();
    if (result == .failed) std.debug.print("Lua failed: {s}\n", .{result.failed.message});
    try std.testing.expect(result == .finished);
    try expect_json(observation, result.finished.observation);
    const logs = result.finished.logs;
    try std.testing.expect(logs.len <= lua.limits.logs_bytes);
    try std.testing.expect(std.mem.endsWith(u8, logs, log_marker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, log_marker));
    try std.testing.expect(std.unicode.utf8ValidateSlice(logs));
    try std.testing.expect(std.mem.find(u8, logs, "dropped") == null);
}

test "lua log byte limit includes spaces and newlines and truncates without failing" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "print(string.rep('x', 65534), ''); return 1");
    const expected = try alloc.alloc(u8, lua.limits.logs_bytes);
    defer alloc.free(expected);
    @memset(expected[0 .. expected.len - 2], 'x');
    expected[expected.len - 2] = ' ';
    expected[expected.len - 1] = '\n';
    try expect_finished(&runner, "1", expected);
    try expect_truncated(&runner, "print(string.rep('x', 65536)); print('dropped'); return 1", "1");
    try expect_truncated(&runner, "print(string.rep('x', 65535)); print(); print({dropped = 1}); return 2", "2");
    try expect_truncated(&runner, "pcall(function() print(string.rep('x', 65536)) end); return 3", "3");
    try expect_truncated(&runner, "print(string.rep('x', 65497) .. string.rep('\\u{e9}', 100)); return 4", "4");
    try runner.begin(alloc, "print('fresh'); return 5");
    try expect_finished(&runner, "5", "fresh\n");

    try runner.begin(alloc,
        \\print(string.rep("x", 32767))
        \\local checkpoint = tools.call("checkpoint", {}); local ready = checkpoint.ok
        \\print(string.rep("y", 32767))
        \\local checkpoint = tools.call("checkpoint", {}); local ready = checkpoint.ok
        \\print("dropped")
        \\return true
    );
    try expect_pending(&runner, &.{.{ .name = "checkpoint" }});
    try runner.@"resume"(&.{"{}"});
    try expect_pending(&runner, &.{.{ .name = "checkpoint" }});
    try runner.@"resume"(&.{"{}"});
    const result = runner.poll();
    try std.testing.expect(result == .finished);
    try expect_json("true", result.finished.observation);
    try std.testing.expect(std.mem.endsWith(u8, result.finished.logs, log_marker));
    try std.testing.expect(result.finished.logs.len <= lua.limits.logs_bytes);
}

test "lua llm helpers accept path keyed items" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local items = {{path = "a.lua", text = "A"}, {id = 7, path = "ignored", text = "B"}}
        \\local mapped = llm.map(items, "Summarize", {type = "string"})
        \\local filtered = llm.filter({{path = "a.lua", text = "A"}}, "Relevant?")
        \\return {mapped = mapped, filtered = filtered}
    );
    try expect_pending(&runner, &.{
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"A\",\"schema\":{\"type\":\"string\"}}" },
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"B\",\"schema\":{\"type\":\"string\"}}" },
    });
    try runner.@"resume"(&.{ "{\"ok\":true,\"result\":{\"json\":\"x\"}}", "{\"ok\":true,\"result\":{\"json\":\"y\"}}" });
    try expect_pending(&runner, &.{.{ .name = "ask_model" }});
    try runner.@"resume"(&.{"{\"ok\":true,\"result\":{\"json\":{\"match\":true,\"reason\":\"yes\"}}}"});
    try expect_finished(&runner, "{\"mapped\":[{\"id\":\"a.lua\",\"ok\":true,\"data\":\"x\"},{\"id\":7,\"ok\":true,\"data\":\"y\"}]," ++
        "\"filtered\":{\"matches\":[{\"id\":\"a.lua\",\"reason\":\"yes\"}],\"failed\":[]}}", "");
    try expect_failure("return llm.map({{text = 'A'}}, 'Summarize', {})", "{path, text}");
}

test "lua returned and tool argument JSON byte limits include syntax overhead" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "return string.rep('x', 262142)");
    const expected = try alloc.alloc(u8, lua.limits.result_bytes);
    defer alloc.free(expected);
    @memset(expected, 'x');
    expected[0] = '"';
    expected[expected.len - 1] = '"';
    const result = runner.poll();
    try std.testing.expect(result == .finished);
    try std.testing.expectEqualStrings(expected, result.finished.observation);
    try expect_failure("return string.rep('x', 262143)", "limit");
    try expect_failure("return string.rep(string.char(0), 43691)", "limit");

    try runner.begin(alloc, "return tools.call('effect', {x = string.rep('x', 262136)})");
    const request = runner.poll();
    try std.testing.expect(request == .pending);
    try std.testing.expectEqual(lua.limits.result_bytes, request.pending[0].args_json.len);
    try runner.@"resume"(&.{"{}"});
    try expect_finished(&runner, "{}", null);
    try expect_failure("tools.call('effect', {x = string.rep('x', 262137)})", "limit");
}

test "lua invalid host envelopes leave the same request available for retry" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "return tools.call('effect', {value = 1})");
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{"{}"}));
    const effect = [_]Call{.{ .name = "effect", .args = "{\"value\":1}" }};
    try expect_pending(&runner, &effect);
    const invalid = [_][]const u8{ "", "bad", "null", "[]", "\"object\"", "{\"value\":}", "{\"value\":1} trailing", "{\"value\":1e9999}" };
    for (invalid) |envelope| {
        try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{envelope}));
        try expect_pending(&runner, &effect);
    }
    const too_big = try alloc.alloc(u8, lua.limits.result_bytes + 1);
    defer alloc.free(too_big);
    @memset(too_big, ' ');
    try std.testing.expectError(error.ResultLimit, runner.@"resume"(&.{too_big}));
    try expect_pending(&runner, &effect);

    const payload = try alloc.alloc(u8, lua.limits.result_bytes - 8);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const exact = try std.fmt.allocPrint(alloc, "{{\"x\":\"{s}\"}}", .{payload});
    defer alloc.free(exact);
    try std.testing.expectEqual(lua.limits.result_bytes, exact.len);
    try runner.@"resume"(&.{exact});
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{"{}"}));
    const result = runner.poll();
    try std.testing.expect(result == .finished);
    try expect_json(exact, result.finished.observation);
}

test "lua JSON nesting boundary is enforced in encoding decoding and host envelopes" {
    const opening = [_]u8{'['} ** 128;
    const closing = [_]u8{']'} ** 128;
    const expected = try std.fmt.allocPrint(alloc, "{s}1{s}", .{ &opening, &closing });
    defer alloc.free(expected);
    try expect_observation("local value = 1; for i = 1, 128 do value = {value} end; return value", expected);
    try expect_observation("return json.decode(string.rep('[', 128) .. '1' .. string.rep(']', 128))", expected);
    try expect_failure("local value = 1; for i = 1, 129 do value = {value} end; return value", "depth");
    try expect_failure("return json.decode(string.rep('[', 129) .. '1' .. string.rep(']', 129))", "depth");

    var host = try Kernel.init(alloc, null);
    defer host.deinit();
    try host.begin(alloc, "return tools.call('effect', {})");
    try std.testing.expect(host.poll() == .pending);
    const envelope = try std.fmt.allocPrint(alloc, "{{\"x\":{s}1{s}}}", .{ &opening, &closing });
    defer alloc.free(envelope);
    try std.testing.expectError(error.InvalidEnvelope, host.@"resume"(&.{envelope}));
    try std.testing.expect(host.poll() == .pending);
    try host.@"resume"(&.{"{\"x\":[]}"});
    try expect_finished(&host, "{\"x\":[]}", null);
}

test "lua heap and recursive stack usage are bounded" {
    try test_tier.requireSlow();
    try expect_failure("return string.rep('x', 64 * 1024 * 1024)", null);
    try expect_failure(
        \\local retained = {}
        \\for i = 1, 10240 do retained[i] = string.rep("x", 8192) .. i end
        \\return #retained
    , null);
    try expect_failure("local function recurse() return 1 + recurse() end; return recurse()", null);
    try expect_failure(
        \\local function recurse()
        \\    local ok, message = pcall(recurse)
        \\    if not ok then error(message) end
        \\end
        \\return recurse()
    , null);
}

test "lua CPU limit cannot be evaded through protected calls error handlers or finalizers" {
    try test_tier.requireSlow();
    try expect_failure("while true do end", "limit");
    try expect_failure("pcall(function() while true do end end); return 1", "limit");
    try expect_failure("while true do pcall(function() while true do end end) end", "limit");
    try expect_failure("xpcall(function() while true do end end, function() while true do end end)", "limit");
    try expect_failure("xpcall(function() error('ordinary') end, function() while true do end end)", "limit");
    try expect_failure(
        \\while true do
        \\    pcall(function()
        \\        string.gsub("x", "x", function() while true do end end)
        \\    end)
        \\end
    , "limit");
    try expect_failure("setmetatable({}, {__gc = function() while true do end end}); return 1", null);
    try expect_failure(
        \\local meta = {}
        \\setmetatable({}, meta)
        \\meta.__gc = function() tools.call("unexpected", {}) end
        \\setmetatable({}, meta)
        \\return 1
    , null);
}

test "lua computation budget is cumulative across tool suspensions" {
    try test_tier.requireSlow();
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local value = 0
        \\for n = 1, 64 do
        \\    local checkpoint = tools.call("checkpoint", {step = n}); local ready = checkpoint.ok
        \\    for i = 1, 100000 do
        \\        value = value + i
        \\        value = value - i
        \\        value = value + 1
        \\    end
        \\end
        \\return value
    );
    var calls: usize = 0;
    const result = while (true) {
        const polled = runner.poll();
        if (polled != .pending) break polled;
        calls += 1;
        try runner.@"resume"(&.{"{}"});
    };
    try std.testing.expect(result == .failed);
    try std.testing.expect(calls > 1 and calls <= lua.limits.tool_calls);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "limit") != null);
}

test "lua action budgets allow exactly the call limit reset per action and fail beyond it" {
    try test_tier.requireSlow();
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    const source =
        \\print(string.rep("x", 65535))
        \\for i = 1, 64 do tools.call("effect", {}) end
        \\return 64
    ;
    var envelopes: [lua.limits.batch_calls][]const u8 = @splat("{}");
    for (0..2) |_| {
        try kernel.begin(alloc, source);
        for (0..lua.limits.tool_calls / lua.limits.batch_calls) |_| {
            const batch = kernel.poll();
            try std.testing.expect(batch == .pending);
            try std.testing.expectEqual(lua.limits.batch_calls, batch.pending.len);
            try kernel.@"resume"(&envelopes);
        }
        const finished = kernel.poll();
        try std.testing.expect(finished == .finished);
        try std.testing.expectEqualStrings("64", finished.finished.observation);
        try std.testing.expectEqual(lua.limits.logs_bytes, finished.finished.logs.len);
    }

    try kernel.begin(alloc, "while true do local h = tools.call('effect', {}); local ready = h.ok end");
    for (0..lua.limits.tool_calls) |_| {
        try expect_pending(&kernel, &.{.{ .name = "effect" }});
        try kernel.@"resume"(&.{"{}"});
    }
    try expect_failed(&kernel, "tool call limit", null);

    try kernel.begin(alloc, "state.before_limit = 9; while true do end");
    try expect_failed(&kernel, "limit", null);
    try std.testing.expect(!kernel.lost());
    try kernel.begin(alloc, "local sum = 0; for i = 1, 10000 do sum = sum + i end; print('fresh'); return {state.before_limit, sum}");
    try expect_finished(&kernel, "[9,50005000]", "fresh\n");
}

test "lua deinit releases a suspended action without host settlement" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local guard <close> = setmetatable({}, {__close = function() while true do end end})
        \\local first = tools.call("first", {}); local ready = first.ok
        \\while true do end
    );
    try expect_pending(&runner, &.{.{ .name = "first" }});
    runner.deinit();
    runner.deinit();
}

test "lua heap exhaustion loses the kernel and requires a fresh namespace" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try expect_action(&kernel, "state.previous = 7; secret = 9; return 1", "1");
    try kernel.begin(alloc, "state.retained = string.rep('x', 64 * 1024 * 1024)");
    try std.testing.expect(kernel.poll() == .failed);
    try std.testing.expect(kernel.lost());
    try std.testing.expectError(error.KernelLost, kernel.begin(alloc, "return state.previous"));
    var fresh = try Kernel.init(alloc, null);
    defer fresh.deinit();
    try expect_action(&fresh, "return secret == nil and next(state) == nil", "true");
}

test "lua protected calls preserve errors arguments multiple returns and suspended tool results" {
    try expect_observation(
        \\local ok, first, missing, last = pcall(function(value)
        \\    return value, nil, "tail"
        \\end, 7)
        \\local token = {}
        \\local failed, result = pcall(function() error(token) end)
        \\local xok, sum, xmissing, xfirst = xpcall(function(a, b)
        \\    return a + b, nil, a
        \\end, function() error("unexpected handler") end, 4, 5)
        \\local xfailed, handled = xpcall(function() error(token) end, function(value)
        \\    return {same = value == token, value = 7}
        \\end)
        \\return {ok, first, missing == nil, last, failed, result == token, xok, sum, xmissing == nil, xfirst, xfailed, handled}
    , "[true,7,true,\"tail\",false,true,true,9,true,4,false,{\"same\":true,\"value\":7}]");

    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local ok, first, tag = pcall(function(seed)
        \\    return tools.call("pcall", {seed = seed}), "first"
        \\end, 3)
        \\local xok, second, xtag = xpcall(function(input)
        \\    return tools.call("xpcall", {input = input.value, previous_ok = ok, previous_tag = tag}), "second"
        \\end, function() error("unexpected handler") end, first)
        \\return {ok, xok, first, second, tag, xtag}
    );
    try expect_pending(&runner, &.{.{ .name = "pcall", .args = "{\"seed\":3}" }});
    try runner.@"resume"(&.{"{\"value\":7}"});
    try expect_pending(&runner, &.{.{ .name = "xpcall", .args = "{\"input\":7,\"previous_ok\":true,\"previous_tag\":\"first\"}" }});
    try runner.@"resume"(&.{"{\"ok\":false}"});
    try expect_finished(&runner, "[true,true,{\"value\":7},{\"ok\":false},\"first\",\"second\"]", null);
}

test "lua tool calls inside nonyieldable callbacks are catchable without leaving a stale request" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local ok = pcall(function()
        \\    return string.gsub("x", "x", function()
        \\        return tools.call("unexpected", {})
        \\    end)
        \\end)
        \\local result = tools.call("expected", {callback_ok = ok})
        \\return {callback_ok = ok, result = result}
    );
    try expect_pending(&runner, &.{.{ .name = "expected", .args = "{\"callback_ok\":false}" }});
    try runner.@"resume"(&.{"{}"});
    try expect_finished(&runner, "{\"callback_ok\":false,\"result\":{}}", null);

    var lazy = try Kernel.init(alloc, null);
    defer lazy.deinit();
    try lazy.begin(alloc,
        \\local h = tools.call("first", {})
        \\local ok = pcall(function() string.gsub("x", "x", function() return h.result end) end)
        \\assert(not ok)
        \\local protected = pcall(function() setmetatable(h, {}) end)
        \\assert(not protected)
        \\local success, result = xpcall(function() return json.encode(h) end, tostring)
        \\assert(success)
        \\return json.decode(result)
    );
    try expect_pending(&lazy, &.{.{ .name = "first" }});
    try lazy.@"resume"(&.{"{\"result\":\"value\"}"});
    try expect_finished(&lazy, "{\"result\":\"value\"}", null);
}

test "lua stored envelopes stay readable after resolution and are poisoned after a failed action" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "state.reply = tools.call('first', {}); saved = tools.call('second', {}); return 7");
    try expect_pending(&kernel, &.{ .{ .name = "first" }, .{ .name = "second" } });
    const denied = "{\"ok\":false,\"error\":\"denied\",\"empty_object\":{},\"empty_array\":[],\"data\":[null,{\"nested\":[]}],\"then\":{\"value\":3}}";
    try kernel.@"resume"(&.{ "{\"ok\":true,\"result\":{\"value\":4}}", denied });
    try expect_finished(&kernel, "7", null);
    try expect_action(&kernel, "return {state.reply.result.value, saved}", "[4," ++ denied ++ "]");

    var failed = try Kernel.init(alloc, null);
    defer failed.deinit();
    try failed.begin(alloc, "state.reply = tools.call('discarded', {}); saved = state.reply; error('broken')");
    try expect_failed(&failed, "; 1 issued tool calls were not executed", null);
    for ([_][]const u8{ "return state.reply.ok", "return saved.result", "return json.encode(state.reply)" }) |source| {
        try failed.begin(alloc, source);
        try expect_failed(&failed, "tool call was not executed: its action failed", null);
        try std.testing.expect(!failed.lost());
    }
    try failed.begin(alloc, "return tools.call('live', {})");
    try expect_pending(&failed, &.{.{ .name = "live" }});
    try failed.@"resume"(&.{"{\"ok\":true}"});
    try std.testing.expect(failed.poll() == .finished);
    try failed.begin(alloc, "return state.reply.ok");
    try expect_failed(&failed, "tool call was not executed: its action failed", null);
}

test "lua lazy independent calls settle as one ordered atomic batch" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local a = tools.call("first", {n = 1})
        \\local b = tools.call("second", {n = 2})
        \\return {a.result, b.result, type(a), getmetatable(a) == nil}
    );
    const batch = [_]Call{ .{ .name = "first", .args = "{\"n\":1}" }, .{ .name = "second", .args = "{\"n\":2}" } };
    try expect_pending(&runner, &batch);
    try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{"{}"}));
    try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{ "{\"result\":1}", "[]" }));
    const oversized = try alloc.alloc(u8, lua.limits.result_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ResultLimit, runner.@"resume"(&.{ "{}", oversized }));
    try expect_pending(&runner, &batch);
    try runner.@"resume"(&.{ "{\"result\":1}", "{\"result\":2}" });
    try expect_finished(&runner, "[1,2,\"table\",true]", null);
}

test "lua tool envelopes omit null object members but preserve null array slots" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local r = tools.call("shell", {}).result
        \\local seen = 0
        \\for key in pairs(r) do
        \\    assert(key ~= "session_id")
        \\    seen = seen + 1
        \\end
        \\assert(not r.session_id and seen == 1)
        \\assert(r.items[2] == json.null and #r.items == 3)
        \\assert(not r.items[3].nested)
        \\assert(json.decode('{"nested":null}').nested == json.null)
        \\return r
    );
    try expect_pending(&runner, &.{.{ .name = "shell" }});
    try runner.@"resume"(&.{"{\"ok\":true,\"result\":{\"session_id\":null,\"items\":[1,null,{\"nested\":null}]}}"});
    try expect_finished(&runner, "{\"items\":[1,null,{}]}", null);
}

test "lua lazy nested argument dependencies force before serialization" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\local first = tools.call("first", {})
        \\local second = tools.call("second", {input = {first}})
        \\return second
    );
    try expect_pending(&runner, &.{.{ .name = "first" }});
    try runner.@"resume"(&.{"{\"ok\":true,\"result\":3}"});
    try expect_pending(&runner, &.{.{ .name = "second", .args = "{\"input\":[{\"ok\":true,\"result\":3}]}" }});
    try runner.@"resume"(&.{"{\"ok\":false}"});
    try expect_finished(&runner, "{\"ok\":false}", null);
}

test "lua lazy handles force through JSON return print and unread finish flush" {
    const sources = [_][]const u8{
        "return json.decode(json.encode(tools.call('first', {})))",
        "return tools.call('first', {})",
        "local h = tools.call('first', {}); print('value', h); return h",
        "state.reply = tools.call('first', {}); return 7",
    };
    for (sources, 0..) |source, i| {
        var runner = try Kernel.init(alloc, null);
        defer runner.deinit();
        try runner.begin(alloc, source);
        try expect_pending(&runner, &.{.{ .name = "first" }});
        try runner.@"resume"(&.{"{\"ok\":true,\"result\":4}"});
        const result = runner.poll();
        try std.testing.expect(result == .finished);
        if (i == 3) {
            try std.testing.expectEqualStrings("7", result.finished.observation);
            try expect_action(&runner, "return state.reply", "{\"ok\":true,\"result\":4}");
        } else try expect_json("{\"ok\":true,\"result\":4}", result.finished.observation);
        if (i == 2) try std.testing.expect(std.mem.find(u8, result.finished.logs, "value {") != null);
    }
}

test "lua lazy failure discards queued calls and reports their count" {
    try test_tier.requireSlow();
    try expect_failure("tools.call('first', {}); tools.call('second', {}); error('broken')", "; 2 issued tool calls were not executed");
    try expect_failure("tools.call('first', {}); return function() end", "; 1 issued tool calls were not executed");
    try expect_failure("tools.call('first', {}); while true do end", "; 1 issued tool calls were not executed");
}

test "lua lazy queue overflow flushes sixteen before issuing the next call" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "for i = 1, 17 do tools.call('effect', {n = i}) end; return 17");
    const first = runner.poll();
    try std.testing.expect(first == .pending);
    try std.testing.expectEqual(lua.limits.batch_calls, first.pending.len);
    for (first.pending, 1..) |request, n| {
        const expected = try std.fmt.allocPrint(alloc, "{{\"n\":{d}}}", .{n});
        defer alloc.free(expected);
        try expect_json(expected, request.args_json);
    }
    var envelopes: [lua.limits.batch_calls][]const u8 = @splat("{}");
    try runner.@"resume"(&envelopes);
    try expect_pending(&runner, &.{.{ .name = "effect", .args = "{\"n\":17}" }});
    try runner.@"resume"(&.{"{}"});
    try expect_finished(&runner, "17", null);
}

test "lua lazy table operations force and preserve plain envelope behavior" {
    const operations = [_][]const u8{
        "local v = h.ok",
        "h.extra = true",
        "local v = #h",
        "for k, v in pairs(h) do end",
        "for k, v in ipairs(h) do end",
        "local v = tostring(h)",
        "local v = h == {}",
        "local ok = pcall(function() return h .. 'x' end); assert(not ok)",
        "local v = rawget(h, 'ok')",
        "rawset(h, 'extra', true)",
        "local v = rawlen(h)",
        "local v = next(h)",
        "local v = json.object(h)",
    };
    for (operations) |operation| {
        const source = try std.fmt.allocPrint(alloc, "local h = tools.call('first', {{}}); {s}; assert(h.ok); return type(h) == 'table'", .{operation});
        defer alloc.free(source);
        var runner = try Kernel.init(alloc, null);
        defer runner.deinit();
        try runner.begin(alloc, source);
        try expect_pending(&runner, &.{.{ .name = "first" }});
        try runner.@"resume"(&.{"{\"ok\":true}"});
        try expect_finished(&runner, "true", null);
    }
}

test "lua action binds per-action inputs object and resets when omitted" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.beginWithInputs(alloc, "return inputs.snippet", "{\"snippet\":\"``param`` ]==] ${x}\"}");
    try expect_finished(&runner, "\"``param`` ]==] ${x}\"", null);
    try runner.begin(alloc, "return next(inputs) == nil");
    try expect_finished(&runner, "true", null);
}
