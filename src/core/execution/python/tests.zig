const std = @import("std");
const test_tier = @import("test_tier");
const python = @import("runner.zig");
const Kernel = python.Kernel;
const alloc = std.testing.allocator;

const Call = struct { name: []const u8, args: []const u8 };

fn expect_json_equal(expected: []const u8, actual: []const u8) !void {
    const expected_json = try std.json.parseFromSlice(std.json.Value, alloc, expected, .{});
    defer expected_json.deinit();
    const actual_json = try std.json.parseFromSlice(std.json.Value, alloc, actual, .{});
    defer actual_json.deinit();
    try expect_json_value(expected_json.value, actual_json.value);
}

fn expect_json_value(expected: std.json.Value, actual: std.json.Value) anyerror!void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .null => {},
        .bool => |value| try std.testing.expectEqual(value, actual.bool),
        .integer => |value| try std.testing.expectEqual(value, actual.integer),
        .float => |value| try std.testing.expectEqual(value, actual.float),
        .number_string => |value| try std.testing.expectEqualStrings(value, actual.number_string),
        .string => |value| try std.testing.expectEqualStrings(value, actual.string),
        .array => |value| {
            try std.testing.expectEqual(value.items.len, actual.array.items.len);
            for (value.items, actual.array.items) |expected_item, actual_item| {
                try expect_json_value(expected_item, actual_item);
            }
        },
        .object => |value| {
            try std.testing.expectEqual(value.count(), actual.object.count());
            var entries = value.iterator();
            while (entries.next()) |entry| {
                const actual_value = actual.object.get(entry.key_ptr.*) orelse return error.TestExpectedEqual;
                try expect_json_value(entry.value_ptr.*, actual_value);
            }
        },
    }
}

fn expect_failure(source: []const u8, contains: ?[]const u8) !void {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, source);
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    if (contains) |text| try std.testing.expect(std.mem.find(u8, result.failed.message, text) != null);
    try std.testing.expect(kernel.poll() == .failed);
}

fn expect_pending(kernel: *Kernel, expected: []const Call) !void {
    const pending = kernel.poll();
    try std.testing.expect(pending == .pending);
    try std.testing.expectEqual(expected.len, pending.pending.len);
    for (expected, pending.pending) |call, actual| {
        try std.testing.expectEqualStrings(call.name, actual.name);
        try expect_json_equal(call.args, actual.args_json);
    }
}

fn expect_finished(kernel: *Kernel, observation: []const u8, logs: []const u8) !void {
    const result = kernel.poll();
    try std.testing.expect(result == .finished);
    try expect_json_equal(observation, result.finished.observation);
    try std.testing.expectEqualStrings(logs, result.finished.logs);
}

fn expect_observation(kernel: *Kernel, source: []const u8, expected: []const u8) !void {
    try kernel.begin(alloc, source);
    const result = kernel.poll();
    try std.testing.expect(result == .finished);
    try expect_json_equal(expected, result.finished.observation);
    try std.testing.expect(!kernel.lost());
}

fn expect_rejected_json(setup: []const u8) !void {
    const consumers = [_][]const u8{
        "return value",
        "tools.call('effect', {'value': value})",
        "print(value)",
    };
    for (consumers) |consumer| {
        const source = try std.fmt.allocPrint(alloc, "{s}\nprint('ready')\n{s}\nreturn None", .{ setup, consumer });
        defer alloc.free(source);
        var kernel = try Kernel.init(alloc, null);
        defer kernel.deinit();
        try kernel.begin(alloc, source);
        const result = kernel.poll();
        try std.testing.expect(result == .failed);
        try std.testing.expectEqualStrings("ready\n", result.failed.logs);
        try std.testing.expect(kernel.poll() == .failed);
    }
}

test "python dependent calls retain locals and do not replay pending effects" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\count = 1
        \\print("before")
        \\first = tools.call("read_file", {"path": "README.md"})
        \\count += 1
        \\print(first["ok"], first["result"]["path"])
        \\second = tools.call("write_file", {"path": first["result"]["path"], "content": count})
        \\return {"count": count, "first": first, "second": second}
    );
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    for (0..3) |_| try expect_pending(&kernel, &.{.{ .name = "read_file", .args = "{\"path\":\"README.md\"}" }});
    try kernel.@"resume"(&.{"{\"ok\":true,\"result\":{\"path\":\"out.txt\"},\"metadata\":{\"version\":2}}"});
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    for (0..3) |_| try expect_pending(&kernel, &.{.{ .name = "write_file", .args = "{\"path\":\"out.txt\",\"content\":2}" }});
    try kernel.@"resume"(&.{"{\"ok\":false,\"error\":{\"type\":\"permission_denied\",\"message\":\"denied\"},\"denial\":{\"reason\":\"policy\"}}"});
    try expect_finished(
        &kernel,
        "{\"count\":2,\"first\":{\"ok\":true,\"result\":{\"path\":\"out.txt\"},\"metadata\":{\"version\":2}},\"second\":{\"ok\":false,\"error\":{\"type\":\"permission_denied\",\"message\":\"denied\"},\"denial\":{\"reason\":\"policy\"}}}",
        "before\ntrue out.txt\n",
    );
    try std.testing.expect(kernel.poll() == .finished);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
}

test "python failures map user source lines across newline styles and resumes" {
    try expect_failure("return )", "line 1");
    try expect_failure("value = 1\nif True\n    return value", "line 2");
    try expect_failure("def fail():\n    value = 1\n    return value / 0\nreturn fail()", "line 3");
    try expect_failure("raise ValueError('useful error')", "useful error");
    for ([_][]const u8{ "\r", "\r\n" }) |newline| {
        var cr_kernel = try Kernel.init(alloc, null);
        defer cr_kernel.deinit();
        const ok = try std.fmt.allocPrint(alloc, "value = 40{s}value += 2{s}return value", .{ newline, newline });
        defer alloc.free(ok);
        try expect_observation(&cr_kernel, ok, "42");
        const source = try std.fmt.allocPrint(alloc, "value = 1{s}value += 2{s}return value / 0", .{ newline, newline });
        defer alloc.free(source);
        try expect_failure(source, "line 3");
    }

    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "value = 4\nprint('before error')\nreturn value / 0");
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "line 3") != null);
    try std.testing.expectEqualStrings("before error\n", result.failed.logs);

    var resumed = try Kernel.init(alloc, null);
    defer resumed.deinit();
    try resumed.begin(alloc,
        \\first = tools.call("read", {})
        \\print("resumed")
        \\return first["result"] / 0
    );
    try std.testing.expect(resumed.poll() == .pending);
    try resumed.@"resume"(&.{"{\"ok\":true,\"result\":2}"});
    const failed = resumed.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "line 3") != null);
    try std.testing.expectEqualStrings("resumed\n", failed.failed.logs);
}

test "python host builtins dynamic code and imports are denied" {
    const sources = [_][]const u8{
        "os\nreturn 1",
        "sys\nreturn 1",
        "io\nreturn 1",
        "open\nreturn 1",
        "__import__\nreturn 1",
        "importlib\nreturn 1",
        "exec\nreturn 1",
        "eval\nreturn 1",
        "compile\nreturn 1",
        "input\nreturn 1",
        "import os\nreturn 1",
        "import sys\nreturn 1",
        "from importlib import import_module\nreturn 1",
        "import json\nreturn 1",
        "__import__('os')\nreturn 1",
        "__import__('file:///etc/passwd')\nreturn 1",
    };
    for (sources) |source| try expect_failure(source, null);
}

test "python imports are rejected at compile time before any tool call issues" {
    for ([_][]const u8{
        "tools.call('effect', {})\nimport json\nreturn 1",
        "state['ran'] = True\nprint('ran')\nif False:\n    from re import compile\nreturn 1",
        "def helper():\n    import os\n    return os\nreturn tools.call('effect', {})",
    }) |source| {
        var kernel = try Kernel.init(alloc, null);
        defer kernel.deinit();
        try kernel.begin(alloc, source);
        const result = kernel.poll();
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.find(u8, result.failed.message, "ImportError: imports are disabled in Python code actions") != null);
        try std.testing.expect(std.mem.find(u8, result.failed.message, "issued tool calls") == null);
        try std.testing.expectEqualStrings("", result.failed.logs);
        try std.testing.expect(!kernel.lost());
        try expect_observation(&kernel, "return 'ran' in state", "false");
    }
    try expect_failure("tools.call('effect', {})\nimport json\nreturn 1", "line 2");
}

test "python request names and exact dict arguments are validated before pending" {
    const sources = [_][]const u8{
        "tools.call('', {})",
        "tools.call('x\\x00y', {})",
        "tools.call(None, {})",
        "tools.call(1, {})",
        "tools.call(True, {})",
        "tools.call([], {})",
        "tools.call('x', [])",
        "tools.call('x', ())",
        "tools.call('x', None)",
        "tools.call('x', 1)",
        "tools.call('x', True)",
        "tools.call('x', 'text')",
    };
    for (sources) |source| try expect_failure(source, null);
}

test "python invalid result envelopes preserve the pending request and the byte limit is exact" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\print("before")
        \\response = tools.call("read", {"path": "in.txt"})
        \\print("after")
        \\return response
    );
    const read = [_]Call{.{ .name = "read", .args = "{\"path\":\"in.txt\"}" }};
    try expect_pending(&kernel, &read);
    const invalid_envelopes = [_][]const u8{ "", "{", "{\"ok\":true} trailing", "null", "1", "[]" };
    for (invalid_envelopes) |envelope| {
        try std.testing.expectError(error.InvalidEnvelope, kernel.@"resume"(&.{envelope}));
        try expect_pending(&kernel, &read);
    }

    const oversized = try alloc.alloc(u8, python.limits.result_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    oversized[0] = '{';
    oversized[oversized.len - 1] = '}';
    try std.testing.expectError(error.ResultLimit, kernel.@"resume"(&.{oversized}));
    try expect_pending(&kernel, &read);

    const exact = oversized[0..python.limits.result_bytes];
    exact[1] = '}';
    try kernel.@"resume"(&.{exact});
    try expect_finished(&kernel, "{}", "before\nafter\n");
}

test "python JSON conversion preserves types escapes NUL bytes surrogates big integers and doubles" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\value = {"tuple": (1, True, False, None, -7, 1.25), "nested": [{"empty": "", "escaped": "\"\\\n\t\r\b\f", "nul": "a\x00b", "snow": "雪"}], "large": 9007199254740993, "key\x00end": "value", "double": 1.2345678901234567}
        \\response = tools.call("echo", value)
        \\return {"sent": value, "received": response}
    );
    const expected_args =
        "{\"tuple\":[1,true,false,null,-7,1.25],\"nested\":[{\"empty\":\"\",\"escaped\":\"\\\"\\\\\\n\\t\\r\\b\\f\",\"nul\":\"a\\u0000b\",\"snow\":\"雪\"}],\"large\":9007199254740993,\"key\\u0000end\":\"value\",\"double\":1.2345678901234567}";
    try expect_pending(&kernel, &.{.{ .name = "echo", .args = expected_args }});
    const envelope = "{\"ok\":true,\"result\":{\"items\":[true,false,null,-9,1.25,\"x\\u0000y\"],\"quote\":\"\\\"\\\\\\n\"},\"key\\u0000end\":\"v\"}";
    try kernel.@"resume"(&.{envelope});
    const expected = try std.fmt.allocPrint(alloc, "{{\"sent\":{s},\"received\":{s}}}", .{ expected_args, envelope });
    defer alloc.free(expected);
    try expect_finished(&kernel, expected, "");

    try kernel.begin(alloc,
        \\response = tools.call("read", {})
        \\return {"text": response["result"]["text"], "exact": response["result"]["value"] == 1234567890123456789012345678901234567890}
    );
    try std.testing.expect(kernel.poll() == .pending);
    try kernel.@"resume"(&.{"{\"ok\":true,\"result\":{\"text\":\"\\ud83d\\ude00\",\"value\":1234567890123456789012345678901234567890}}"});
    try expect_finished(&kernel, "{\"text\":\"\xf0\x9f\x98\x80\",\"exact\":true}", "");
}

test "python JSON encoding rejects non-JSON values at every serialization boundary" {
    try test_tier.requireSlow();
    const setups = [_][]const u8{
        "value = {1: 'integer'}",
        "value = {'nested': [{None: 'none'}]}",
        "value = {1, 2}",
        "value = lambda: 1",
        "value = b'bytes'",
        "class Value:\n    def __str__(self):\n        raise ValueError('must not stringify')\nvalue = Value()",
        "class Value(dict):\n    pass\nvalue = Value({'x': 1})",
        "value = float('inf')",
        "value = {'nested': [float('nan')]}",
        "value = []\nvalue.append(value)",
        "value = {}\nvalue['self'] = value",
        "value = chr(0xd800)",
        "value = {chr(0xd800): 'key'}",
    };
    for (setups) |setup| try expect_rejected_json(setup);
    const invalid_utf8 = [_][]const u8{
        "return b'\\xff'.decode()",
        "tools.call('x', {'value': b'\\xff'.decode()})",
        "return {b'\\xff'.decode(): 'key'}",
    };
    for (invalid_utf8) |source| try expect_failure(source, null);
}

test "python source byte limit is inclusive" {
    const source = try alloc.alloc(u8, python.limits.source_bytes + 1);
    defer alloc.free(source);
    @memset(source, 'x');
    const prefix = "return 1\n#";
    @memcpy(source[0..prefix.len], prefix);
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try std.testing.expectError(error.SourceLimit, kernel.begin(alloc, source));
    try kernel.begin(alloc, source[0..python.limits.source_bytes]);
    try expect_finished(&kernel, "1", "");
}

const log_marker = "\n[logs truncated at 64 KiB]\n";

fn expect_truncated_logs(logs: []const u8) !void {
    try std.testing.expect(logs.len <= python.limits.logs_bytes);
    try std.testing.expect(std.mem.endsWith(u8, logs, log_marker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, log_marker));
    try std.testing.expect(std.unicode.utf8ValidateSlice(logs));
}

test "python log limit counts the newline and truncates without failing across suspensions" {
    const exact = try std.fmt.allocPrint(alloc, "print('x' * {d})", .{python.limits.logs_bytes - 1});
    defer alloc.free(exact);
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    for (0..2) |_| {
        try kernel.begin(alloc, exact);
        const result = kernel.poll();
        try std.testing.expect(result == .finished);
        try std.testing.expectEqual(@as(usize, python.limits.logs_bytes), result.finished.logs.len);
        try std.testing.expectEqual(@as(u8, '\n'), result.finished.logs[result.finished.logs.len - 1]);
    }

    for ([_][]const u8{
        "state['after_limit'] = 0\nprint('x' * 65536)\nprint('dropped')\nstate['after_limit'] = 42\nreturn 42",
        "try:\n    print('x' * 65536)\nexcept Exception:\n    pass\nprint({'dropped': 1})\nreturn 42",
        "print('x' * 65497 + '\\u00e9' * 100)\nreturn 42",
    }) |source| {
        try kernel.begin(alloc, source);
        const result = kernel.poll();
        try std.testing.expect(result == .finished);
        try expect_json_equal("42", result.finished.observation);
        try expect_truncated_logs(result.finished.logs);
        try std.testing.expect(std.mem.find(u8, result.finished.logs, "dropped") == null);
        try std.testing.expect(!kernel.lost());
    }
    try kernel.begin(alloc, "print('recovered')\nreturn state['after_limit']");
    try expect_finished(&kernel, "42", "recovered\n");

    const half = python.limits.logs_bytes / 2;
    const cumulative = try std.fmt.allocPrint(
        alloc,
        "print('x' * {d})\nlen(tools.call('effect', {{}}))\nprint('y' * {d})\nprint('overflow')\nreturn 7",
        .{ half - 1, half - 1 },
    );
    defer alloc.free(cumulative);
    var suspended = try Kernel.init(alloc, null);
    defer suspended.deinit();
    try suspended.begin(alloc, cumulative);
    try std.testing.expect(suspended.poll() == .pending);
    try suspended.@"resume"(&.{"{}"});
    const overflow = suspended.poll();
    try std.testing.expect(overflow == .finished);
    try expect_json_equal("7", overflow.finished.observation);
    try expect_truncated_logs(overflow.finished.logs);
    try std.testing.expectEqual(@as(u8, '\n'), overflow.finished.logs[half - 1]);
    try std.testing.expect(std.mem.find(u8, overflow.finished.logs, "overflow") == null);
}

test "python result and tool argument JSON byte limits are inclusive" {
    const exact = try std.fmt.allocPrint(alloc, "return 'x' * {d}", .{python.limits.result_bytes - 2});
    defer alloc.free(exact);
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, exact);
    const result = kernel.poll();
    try std.testing.expect(result == .finished);
    try std.testing.expectEqual(@as(usize, python.limits.result_bytes), result.finished.observation.len);

    const too_large = try std.fmt.allocPrint(alloc, "return 'x' * {d}", .{python.limits.result_bytes - 1});
    defer alloc.free(too_large);
    try kernel.begin(alloc, too_large);
    const failed = kernel.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "output limit") != null);
    try std.testing.expect(!kernel.lost());
    try expect_observation(&kernel, "return 42", "42");

    const args = try std.fmt.allocPrint(alloc, "tools.call('effect', {{'x': 'x' * {d}}})\nreturn True", .{python.limits.result_bytes - 8});
    defer alloc.free(args);
    try kernel.begin(alloc, args);
    const request = kernel.poll();
    try std.testing.expect(request == .pending);
    try std.testing.expectEqual(@as(usize, python.limits.result_bytes), request.pending[0].args_json.len);
    try kernel.@"resume"(&.{"{}"});
    try expect_finished(&kernel, "true", "");

    const args_too_large = try std.fmt.allocPrint(alloc, "tools.call('effect', {{'x': 'x' * {d}}})", .{python.limits.result_bytes - 7});
    defer alloc.free(args_too_large);
    try expect_failure(args_too_large, "output limit");
}

test "python tool call limit allows exactly the limit per action and keeps mutations on overflow" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    const exact = try std.fmt.allocPrint(
        alloc,
        "completed = 0\nfor index in range({d}):\n    response = tools.call('effect', {{'index': index}})\n    completed += response['ok']\nreturn completed",
        .{python.limits.tool_calls},
    );
    defer alloc.free(exact);
    const expected = try std.fmt.allocPrint(alloc, "{d}", .{python.limits.tool_calls});
    defer alloc.free(expected);
    for (0..2) |_| {
        try kernel.begin(alloc, exact);
        for (0..python.limits.tool_calls) |_| {
            try std.testing.expect(kernel.poll() == .pending);
            try kernel.@"resume"(&.{"{\"ok\":true}"});
        }
        try expect_finished(&kernel, expected, "");
    }

    try kernel.begin(alloc,
        \\state["completed"] = 0
        \\while True:
        \\    len(tools.call("effect", {}))
        \\    state["completed"] += 1
    );
    for (0..python.limits.tool_calls) |_| {
        try expect_pending(&kernel, &.{.{ .name = "effect", .args = "{}" }});
        try kernel.@"resume"(&.{"{}"});
    }
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "tool call limit") != null);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    try std.testing.expect(!kernel.lost());
    try kernel.begin(alloc, "return [state['completed'], tools.call('after_limit', {})]");
    try expect_pending(&kernel, &.{.{ .name = "after_limit", .args = "{}" }});
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    const recovered = try std.fmt.allocPrint(alloc, "[{d},{{\"ok\":true}}]", .{python.limits.tool_calls});
    defer alloc.free(recovered);
    try expect_finished(&kernel, recovered, "");
}

test "python heap recursion and compute limits are bounded and compute failures keep the kernel usable" {
    try test_tier.requireSlow();
    const allocation = try std.fmt.allocPrint(alloc, "value = 'x' * {d}\nreturn len(value)", .{python.limits.heap_bytes * 2});
    defer alloc.free(allocation);
    try expect_failure(allocation, null);
    try expect_failure("def recurse():\n    return recurse()\nreturn recurse()", null);

    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\global count
        \\count = 41
        \\state["before_limit"] = "retained"
        \\while True:
        \\    pass
    );
    const failed = kernel.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "compute limit") != null);
    try std.testing.expect(!kernel.lost());
    try expect_observation(&kernel, "global count\ncount += 1\nreturn [count, state['before_limit']]", "[42,\"retained\"]");
}

test "python heap exhaustion cannot be caught and loses the kernel" {
    try test_tier.requireSlow();
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\tools.call("unsent", {})
        \\held = []
        \\try:
        \\    while True:
        \\        held.append("x" * 1048576)
        \\except MemoryError:
        \\    print("must not catch")
        \\tools.call("must_not_run", {})
        \\return 1
    );
    const failed = kernel.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "MemoryError") != null);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "; 1 issued tool calls were not executed") != null);
    try std.testing.expectEqualStrings("", failed.failed.logs);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    try std.testing.expect(kernel.lost());
    try std.testing.expectError(error.KernelLost, kernel.begin(alloc, "return 1"));
}

test "python cancellation before evaluation prevents source effects and resets for the next action" {
    var flag = std.atomic.Value(bool).init(true);
    var kernel = try Kernel.init(alloc, &flag);
    defer kernel.deinit();
    try kernel.begin(alloc, "print('must not run')\ntools.call('must_not_run', {})\nreturn 1");
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Python action cancelled", result.failed.message);
    try std.testing.expectEqualStrings("", result.failed.logs);
    flag.store(false, .release);
    const again = kernel.poll();
    try std.testing.expect(again == .failed);
    try std.testing.expectEqualStrings("Python action cancelled", again.failed.message);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    try std.testing.expect(!kernel.lost());
    try kernel.begin(alloc, "print('recovered')\nreturn state == {}");
    try expect_finished(&kernel, "true", "recovered\n");
}

test "python cancellation after resume or while a batch is pending prevents further effects" {
    var flag = std.atomic.Value(bool).init(false);
    var kernel = try Kernel.init(alloc, &flag);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\state["before_cancel"] = 41
        \\print("before")
        \\first = tools.call("first", {})
        \\len(first)
        \\print("must not run")
        \\tools.call("second", {"value": first})
        \\return 1
    );
    try expect_pending(&kernel, &.{.{ .name = "first", .args = "{}" }});
    flag.store(true, .release);
    try kernel.@"resume"(&.{"{\"ok\":true,\"result\":1}"});
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Python action cancelled", result.failed.message);
    try std.testing.expectEqualStrings("before\n", result.failed.logs);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    try std.testing.expect(!kernel.lost());
    flag.store(false, .release);
    try expect_observation(&kernel, "return state['before_cancel'] + 1", "42");

    try kernel.begin(alloc,
        \\print("before")
        \\a = tools.call("first", {})
        \\b = tools.call("second", {})
        \\print(a)
        \\print("must not run", b)
    );
    try expect_pending(&kernel, &.{ .{ .name = "first", .args = "{}" }, .{ .name = "second", .args = "{}" } });
    flag.store(true, .release);
    const cancelled = kernel.poll();
    try std.testing.expect(cancelled == .failed);
    try std.testing.expectEqualStrings("Python action cancelled", cancelled.failed.message);
    try std.testing.expectEqualStrings("before\n", cancelled.failed.logs);
    try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{ "{}", "{}" }));
    try std.testing.expect(!kernel.lost());
}

test "python deinit is idempotent for idle suspended and resumed kernels" {
    var fresh = try Kernel.init(alloc, null);
    fresh.deinit();
    fresh.deinit();

    var suspended = try Kernel.init(alloc, null);
    defer suspended.deinit();
    try suspended.begin(alloc,
        \\values = ["retained" * 1024]
        \\len(tools.call("first", {"value": values[0]}))
        \\print("must not resume")
        \\while True:
        \\    pass
    );
    try std.testing.expect(suspended.poll() == .pending);
    suspended.deinit();
    suspended.deinit();

    var resumed = try Kernel.init(alloc, null);
    defer resumed.deinit();
    try resumed.begin(alloc,
        \\response = tools.call("first", {})
        \\print("must not resume", response)
        \\while True:
        \\    pass
    );
    try std.testing.expect(resumed.poll() == .pending);
    try resumed.@"resume"(&.{"{\"ok\":true,\"result\":{\"items\":[1,2,3]}}"});
    resumed.deinit();
    resumed.deinit();
}

test "python large expanded bound method arguments fail without a stack fallback" {
    try expect_failure("args = [None] * 700000\nbound = [].append\nbound(*args)", null);
}

test "python unhandled exception formatting cannot run argument or subtype converters" {
    const sources = [_][]const u8{
        \\class Value:
        \\    def __str__(self):
        \\        print("must not stringify")
        \\        tools.call("unexpected", {})
        \\        return "converted"
        \\    def __repr__(self):
        \\        print("must not repr")
        \\        tools.call("unexpected", {})
        \\        return "converted"
        \\raise ValueError(Value())
        ,
        \\class UnsafeError(ValueError):
        \\    def __str__(self):
        \\        print("must not stringify exception")
        \\        tools.call("unexpected", {})
        \\        return "converted"
        \\    def __repr__(self):
        \\        print("must not repr exception")
        \\        tools.call("unexpected", {})
        \\        return "converted"
        \\raise UnsafeError("direct string argument")
        ,
    };
    for (sources) |source| {
        var kernel = try Kernel.init(alloc, null);
        defer kernel.deinit();
        try kernel.begin(alloc, source);
        const result = kernel.poll();
        try std.testing.expect(result == .failed);
        try std.testing.expectEqualStrings("", result.failed.logs);
        try std.testing.expectError(error.NoPendingToolCall, kernel.@"resume"(&.{"{}"}));
    }
}

test "python state globals functions and live values persist across actions while locals disappear" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try expect_observation(&kernel,
        \\assert state == {}
        \\global count, add
        \\count = 40
        \\def add(amount):
        \\    global count
        \\    count += amount
        \\    state["history"].append(count)
        \\    return count
        \\value = 42
        \\def helper():
        \\    return value
        \\state["history"] = []
        \\state["add"] = add
        \\state["callback"] = lambda value: value + 1
        \\state["set"] = {3, 1, 2}
        \\state["bytes"] = b"raw"
        \\state["self"] = state
        \\state["large"] = "x" * 300000
        \\return add(1)
    , "41");
    try expect_observation(&kernel, "state = {'local': True}\nreturn state", "{\"local\":true}");
    try expect_observation(&kernel,
        \\missing = []
        \\try:
        \\    value
        \\except NameError:
        \\    missing.append("value")
        \\try:
        \\    helper
        \\except NameError:
        \\    missing.append("helper")
        \\return {"count": state["add"](1), "history": state["history"], "same": state["add"] is add, "missing": missing, "callback": state["callback"](41), "set": sorted(state["set"]), "bytes": len(state["bytes"]), "cycle": state["self"] is state, "large": len(state["large"])}
    , "{\"count\":42,\"history\":[41,42],\"same\":true,\"missing\":[\"value\",\"helper\"],\"callback\":42,\"set\":[1,2,3],\"bytes\":3,\"cycle\":true,\"large\":300000}");
    try expect_observation(&kernel, "global state\nstate = lambda value: value + 1", "null");
    try expect_observation(&kernel, "return [count, state(41)]", "[42,42]");

    var fresh = try Kernel.init(alloc, null);
    defer fresh.deinit();
    try expect_observation(&fresh, "try:\n    count\nexcept NameError:\n    return state == {}", "true");
}

test "python mutations before runtime and encoding failures survive" {
    try test_tier.requireSlow();
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\global count
        \\count = 1
        \\state["items"] = [1]
        \\scratch = ["x" * 65536 for _ in range(64)]
        \\print("before failure")
        \\raise ValueError("failed action")
    );
    const failed = kernel.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "failed action") != null);
    try std.testing.expectEqualStrings("before failure\n", failed.failed.logs);
    try std.testing.expect(!kernel.lost());
    try expect_observation(&kernel, "return [count, state['items']]", "[1,[1]]");
    try kernel.begin(alloc, "global count\ncount += 1\nstate['items'].append(2)\nreturn lambda: None");
    try std.testing.expect(kernel.poll() == .failed);
    try expect_observation(&kernel, "return [count, state['items']]", "[2,[1,2]]");
    for (0..24) |_| {
        try expect_observation(&kernel,
            \\scratch = ["x" * 65536 for _ in range(64)]
            \\return [len(scratch[-1]), count, state["items"][-1]]
        , "[65536,2,2]");
    }
}

test "python begin is busy before polling while pending and before continuation" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "print('once')\nreturn tools.call('first', {})");
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "print('must not run')"));
    try expect_pending(&kernel, &.{.{ .name = "first", .args = "{}" }});
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "return 99"));
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "return 99"));
    try expect_finished(&kernel, "{\"ok\":true}", "once\n");
    try expect_observation(&kernel, "return 42", "42");
}

test "python independent lazy calls batch in issue order and capture arguments immediately" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\args = {"n": 1}
        \\first = tools.call("first", args)
        \\args["n"] = 2
        \\second = tools.call("second", args)
        \\print("issued")
        \\return [second["result"], first["result"], first]
    );
    const batch = [_]Call{
        .{ .name = "first", .args = "{\"n\":1}" },
        .{ .name = "second", .args = "{\"n\":2}" },
    };
    for (0..3) |_| try expect_pending(&kernel, &batch);
    try kernel.@"resume"(&.{ "{\"ok\":true,\"result\":1}", "{\"ok\":true,\"result\":2}" });
    try expect_finished(&kernel, "[2,1,{\"ok\":true,\"result\":1}]", "issued\n");
}

test "python llm helpers accept path keyed items" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\items = [{"path": "a.py", "text": "A"}, {"id": 7, "path": "ignored", "text": "B"}]
        \\mapped = llm.map(items, "Summarize", {"type": "string"})
        \\filtered = llm.filter([{"path": "a.py", "text": "A"}], "Relevant?")
        \\return {"mapped": mapped, "filtered": filtered}
    );
    try expect_pending(&kernel, &.{
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"A\",\"schema\":{\"type\":\"string\"}}" },
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"B\",\"schema\":{\"type\":\"string\"}}" },
    });
    try kernel.@"resume"(&.{ "{\"ok\":true,\"result\":{\"json\":\"x\"}}", "{\"ok\":true,\"result\":{\"json\":\"y\"}}" });
    const pending = kernel.poll();
    try std.testing.expect(pending == .pending);
    try std.testing.expectEqual(@as(usize, 1), pending.pending.len);
    try std.testing.expectEqualStrings("ask_model", pending.pending[0].name);
    try kernel.@"resume"(&.{"{\"ok\":true,\"result\":{\"json\":{\"match\":true,\"reason\":\"yes\"}}}"});
    try expect_finished(&kernel, "{\"mapped\":[{\"id\":\"a.py\",\"ok\":true,\"data\":\"x\"},{\"id\":7,\"ok\":true,\"data\":\"y\"}]," ++
        "\"filtered\":{\"matches\":[{\"id\":\"a.py\",\"reason\":\"yes\"}],\"failed\":[]}}", "");
    try expect_failure("return llm.map([{'text': 'A'}], 'Summarize', {})", "{path, text}");
}

test "python unresolved nested arguments flush dependencies before serialization" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\first = tools.call("first", {})
        \\second = tools.call("second", {"prefix": 7, "nested": [first]})
        \\return second
    );
    try expect_pending(&kernel, &.{.{ .name = "first", .args = "{}" }});
    try kernel.@"resume"(&.{"{\"ok\":false,\"result\":3}"});
    try expect_pending(&kernel, &.{.{ .name = "second", .args = "{\"prefix\":7,\"nested\":[{\"ok\":false,\"result\":3}]}" }});
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try expect_finished(&kernel, "{\"ok\":true}", "");
}

test "python lazy dict observations force a batch" {
    const expressions = [_][]const u8{
        "h['ok']", "h.get('ok')", "list(h.items())", "'ok' in h", "len(h)", "h == {'ok': True}", "str(h)", "[h]",
    };
    for (expressions) |expression| {
        const source = try std.fmt.allocPrint(alloc, "h = tools.call('read', {{}})\nreturn {s}", .{expression});
        defer alloc.free(source);
        var kernel = try Kernel.init(alloc, null);
        defer kernel.deinit();
        try kernel.begin(alloc, source);
        try expect_pending(&kernel, &.{.{ .name = "read", .args = "{}" }});
        try kernel.@"resume"(&.{"{\"ok\":true}"});
        try std.testing.expect(kernel.poll() == .finished);
    }
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "h = tools.call('read', {})\nprint(h)\nreturn isinstance(h, dict)");
    try std.testing.expect(kernel.poll() == .pending);
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try expect_finished(&kernel, "false", "{\"ok\":true}\n");
}

test "python unread calls flush at finish and stored handles survive later actions" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\global saved
        \\saved = tools.call("first", {})
        \\state["reply"] = tools.call("second", {})
        \\tools.call("discarded", {})
        \\print("body finished")
        \\return {"captured": 7}
    );
    try expect_pending(&kernel, &.{
        .{ .name = "first", .args = "{}" },
        .{ .name = "second", .args = "{}" },
        .{ .name = "discarded", .args = "{}" },
    });
    try kernel.@"resume"(&.{ "{\"result\":1}", "{\"result\":2}", "{}" });
    try expect_finished(&kernel, "{\"captured\":7}", "body finished\n");
    try expect_observation(&kernel, "return [saved['result'], state['reply']['result']]", "[1,2]");
}

test "python failed actions discard unsent calls and permanently poison stored unresolved handles" {
    try expect_failure("tools.call('unsent', {})\nreturn object()", "; 1 issued tool calls were not executed");

    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\global abandoned
        \\abandoned = tools.call("unsent_global", {})
        \\state["abandoned"] = tools.call("unsent_state", {})
        \\raise ValueError("failed action")
    );
    const failed = kernel.poll();
    try std.testing.expect(failed == .failed);
    try std.testing.expect(std.mem.find(u8, failed.failed.message, "; 2 issued tool calls were not executed") != null);
    try std.testing.expect(!kernel.lost());

    const readers = [_][]const u8{ "return abandoned['ok']", "return state['abandoned']['ok']" };
    for (readers) |source| {
        try kernel.begin(alloc, source);
        const poisoned = kernel.poll();
        try std.testing.expect(poisoned == .failed);
        try std.testing.expect(std.mem.find(u8, poisoned.failed.message, "tool call was not executed: its action failed") != null);
        try std.testing.expect(!kernel.lost());
    }

    try kernel.begin(alloc, "tools.call('must_not_join', {})\nreturn state['abandoned']['ok']");
    const isolated = kernel.poll();
    try std.testing.expect(isolated == .failed);
    try std.testing.expect(std.mem.find(u8, isolated.failed.message, "tool call was not executed: its action failed") != null);
    try std.testing.expect(std.mem.find(u8, isolated.failed.message, "; 1 issued tool calls were not executed") != null);
}

test "python invalid batch envelopes apply nothing and preserve the entire batch" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\a = tools.call("first", {})
        \\b = tools.call("second", {})
        \\return [a, b]
    );
    const batch = [_]Call{
        .{ .name = "first", .args = "{}" },
        .{ .name = "second", .args = "{}" },
    };
    try expect_pending(&kernel, &batch);
    try std.testing.expectError(error.InvalidEnvelope, kernel.@"resume"(&.{}));
    try std.testing.expectError(error.InvalidEnvelope, kernel.@"resume"(&.{"{}"}));
    try std.testing.expectError(error.InvalidEnvelope, kernel.@"resume"(&.{ "{}", "[]" }));
    const oversized = try alloc.alloc(u8, python.limits.result_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    try std.testing.expectError(error.ResultLimit, kernel.@"resume"(&.{ "{}", oversized }));
    try expect_pending(&kernel, &batch);
    try kernel.@"resume"(&.{ "{\"result\":1}", "{\"result\":2}" });
    try expect_finished(&kernel, "[{\"result\":1},{\"result\":2}]", "");
}

test "python batch capacity flushes before the next request and overflow discards the last unsent batch" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc, "for n in range(17):\n    tools.call('read', {'n': n})\nreturn 7");
    const full = kernel.poll();
    try std.testing.expect(full == .pending);
    try std.testing.expectEqual(python.limits.batch_calls, full.pending.len);
    var replies: [python.limits.batch_calls][]const u8 = @splat("{}");
    try kernel.@"resume"(&replies);
    try expect_pending(&kernel, &.{.{ .name = "read", .args = "{\"n\":16}" }});
    try kernel.@"resume"(&.{"{}"});
    try expect_finished(&kernel, "7", "");

    try kernel.begin(alloc, "for n in range(65):\n    tools.call('read', {'n': n})");
    for (0..3) |_| {
        const pending = kernel.poll();
        try std.testing.expect(pending == .pending);
        try std.testing.expectEqual(python.limits.batch_calls, pending.pending.len);
        try kernel.@"resume"(&replies);
    }
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Python tool call limit exceeded; 16 issued tool calls were not executed", result.failed.message);
}

test "python runtime supports the generator closure formatting slice and dict features actions rely on" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\def generate():
        \\    yield 1
        \\    yield from range(2, 4)
        \\assert list(generate()) == [1, 2, 3]
        \\def exchange():
        \\    value = yield 1
        \\    yield value + 1
        \\g = exchange()
        \\assert next(g) == 1
        \\assert g.send(4) == 5
        \\g.close()
        \\def outer(base):
        \\    total = base
        \\    def inner(amount=2, *, scale=1):
        \\        nonlocal total
        \\        total += amount * scale
        \\        return total
        \\    return inner
        \\closure = outer(3)
        \\assert closure() == 5
        \\assert closure(amount=3, scale=2) == 11
        \\assert "{:04d} {:.2f}".format(3, 1.25) == "0003 1.25"
        \\assert "%04d %.2f" % (3, 1.25) == "0003 1.25"
        \\assert [str({}), str([1]), repr({}), repr([1])] == ["{}", "[1]", "{}", "[1]"]
        \\try:
        \\    raise ValueError("probe")
        \\except ValueError as error:
        \\    print(str(error), repr(error))
        \\finally:
        \\    marker = True
        \\assert marker
        \\mapping = {"a": 1, "b": 2}
        \\assert mapping.setdefault("c", 3) == 3
        \\mapping.update({"d": 4})
        \\assert mapping.pop("d") == 4
        \\assert dict.fromkeys(["x", "y"], 7) == {"x": 7, "y": 7}
        \\return [i for i in range(3)]
    );
    const result = kernel.poll();
    if (result == .failed) std.debug.print("Python runtime probe failed: {s}\n", .{result.failed.message});
    try std.testing.expect(result == .finished);
    try expect_json_equal("[0,1,2]", result.finished.observation);
    try std.testing.expect(std.mem.find(u8, result.finished.logs, "probe") != null);
}

test "python action binds per-action inputs dict and resets when omitted" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.beginWithInputs(alloc, "return inputs['snippet']", "{\"snippet\":\"\\\"\\\"\\\"docstring\\\"\\\"\\\" ``backtick``\"}");
    try expect_finished(&kernel, "\"\\\"\\\"\\\"docstring\\\"\\\"\\\" ``backtick``\"", "");
    try kernel.begin(alloc, "return len(inputs)");
    try expect_finished(&kernel, "0", "");
}
