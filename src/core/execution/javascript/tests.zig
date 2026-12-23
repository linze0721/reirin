const std = @import("std");
const test_tier = @import("test_tier");
const js = @import("runner.zig");
const native = @import("native.zig");
const Kernel = js.Kernel;
const alloc = std.testing.allocator;

const Call = struct { name: []const u8, args: ?[]const u8 = null };

const ok_envelopes = [_][]const u8{"{}"} ** js.limits.batch_calls;

fn expect_failure(source: []const u8, contains: ?[]const u8) !void {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, source);
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    if (contains) |text| try std.testing.expect(std.mem.find(u8, result.failed.message, text) != null);
    try std.testing.expect(runner.poll() == .failed);
}

fn expect_pending(kernel: *Kernel, expected: []const Call) !void {
    const request = kernel.poll();
    if (request == .failed) std.debug.print("JavaScript failed before yielding a tool request: {s}\n", .{request.failed.message});
    try std.testing.expect(request == .pending);
    try std.testing.expectEqual(expected.len, request.pending.len);
    for (expected, request.pending) |call, actual| {
        try std.testing.expectEqualStrings(call.name, actual.name);
        if (call.args) |args| try std.testing.expectEqualStrings(args, actual.args_json);
    }
}

fn expect_finished(kernel: *Kernel, observation: []const u8, logs: ?[]const u8) !void {
    const result = kernel.poll();
    try std.testing.expect(result == .finished);
    try std.testing.expectEqualStrings(observation, result.finished.observation);
    if (logs) |text| try std.testing.expectEqualStrings(text, result.finished.logs);
}

fn expect_failed(kernel: *Kernel, contains: []const u8) !void {
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, contains) != null);
}

fn expect_failed_suffix(kernel: *Kernel, suffix: []const u8) !void {
    const result = kernel.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.endsWith(u8, result.failed.message, suffix));
}

fn expect_action(kernel: *Kernel, source: []const u8, observation: []const u8) !void {
    try kernel.begin(alloc, source);
    try expect_finished(kernel, observation, null);
}

fn expect_numbered_batch(kernel: *Kernel, name: []const u8, first_index: usize, count: usize) !void {
    const request = kernel.poll();
    try std.testing.expect(request == .pending);
    try std.testing.expectEqual(count, request.pending.len);
    for (request.pending, first_index..) |call, n| {
        try std.testing.expectEqualStrings(name, call.name);
        const expected = try std.fmt.allocPrint(alloc, "{{\"n\":{d}}}", .{n});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, call.args_json);
    }
}

test "javascript dependent awaits preserve locals and never replay tools" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\let count = 1;
        \\console.log("before");
        \\const first = await tools.call("read_file", {path:"README.md"});
        \\console.log(first);
        \\const second = await tools.call("write_file", {path: first.path, content: ++count});
        \\return {count, second};
    );
    const read = [_]Call{.{ .name = "read_file", .args = "{\"path\":\"README.md\"}" }};
    try expect_pending(&runner, &read);
    try expect_pending(&runner, &read);
    try runner.@"resume"(&.{"{\"path\":\"out.txt\"}"});
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{"{}"}));
    try expect_pending(&runner, &.{.{ .name = "write_file", .args = "{\"path\":\"out.txt\",\"content\":2}" }});
    try runner.@"resume"(&.{"{\"ok\":false,\"error\":\"denied\"}"});
    try expect_finished(&runner, "{\"count\":2,\"second\":{\"ok\":false,\"error\":\"denied\"}}", "before\n{\"path\":\"out.txt\"}\n");
}

test "javascript tool handles serialize eagerly and cache one request for every consumer" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\let serializations = 0;
        \\const args = {value:1, toJSON(){serializations++; return {value:this.value}}};
        \\const d = tools.call('effect',args);
        \\args.value = 2;
        \\const first = await d;
        \\args.value = 3;
        \\for (let i=0;i<100;i++) if (await d !== first) throw 'different result';
        \\const [a,b,c] = await Promise.all([d, d, d.then(value => value)]);
        \\return {serializations, same:a === first && b === first && c === first, frozen:Object.isFrozen(d),
        \\  null_proto:Object.getPrototypeOf(d) === null, keys:Reflect.ownKeys(d).join(','),
        \\  tools:Reflect.ownKeys(tools).join(','), hidden:typeof host_call === 'undefined' && typeof activate === 'undefined'};
    );
    try expect_pending(&runner, &.{.{ .name = "effect", .args = "{\"value\":1}" }});
    try runner.@"resume"(&.{"{\"ok\":true}"});
    try expect_finished(&runner, "{\"serializations\":1,\"same\":true,\"frozen\":true,\"null_proto\":true,\"keys\":\"then\",\"tools\":\"call\",\"hidden\":true}", null);
}

test "javascript unawaited calls and continuations drain within their originating action" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\tools.call('effect',{}).then(async () => {
        \\  state.n = 99;
        \\  console.log('late');
        \\  state.reply = await tools.call('continuation', {n:state.n});
        \\  console.log('settled');
        \\});
        \\state.n = 2;
        \\console.log('captured');
        \\return {n:state.n};
    );
    try expect_pending(&kernel, &.{.{ .name = "effect" }});
    try kernel.@"resume"(&.{"{}"});
    try expect_pending(&kernel, &.{.{ .name = "continuation", .args = "{\"n\":99}" }});
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try expect_finished(&kernel, "{\"n\":2}", "captured\nlate\nsettled\n");
    try std.testing.expect(!kernel.lost());
    try expect_action(&kernel, "return {n:state.n, ok:state.reply.ok};", "{\"n\":99,\"ok\":true}");
}

test "javascript Promise combinators expose calls in issue order and treat tool errors as fulfilled envelopes" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\return await Promise.all([
        \\  tools.call('first',{n:1}), tools.call('second',{n:2}), tools.call('third',{n:3})
        \\]);
    );
    try expect_pending(&runner, &.{
        .{ .name = "first", .args = "{\"n\":1}" },
        .{ .name = "second", .args = "{\"n\":2}" },
        .{ .name = "third", .args = "{\"n\":3}" },
    });
    try runner.@"resume"(&.{ "{\"value\":1}", "{\"value\":2}", "{\"value\":3}" });
    try expect_finished(&runner, "[{\"value\":1},{\"value\":2},{\"value\":3}]", null);
    try std.testing.expect(!runner.lost());

    try runner.begin(alloc, "return await Promise.allSettled([tools.call('first',{}),tools.call('second',{})]);");
    try expect_pending(&runner, &.{ .{ .name = "first" }, .{ .name = "second" } });
    try runner.@"resume"(&.{ "{\"ok\":true}", "{\"ok\":false,\"error\":\"denied\"}" });
    try expect_finished(&runner, "[{\"status\":\"fulfilled\",\"value\":{\"ok\":true}},{\"status\":\"fulfilled\",\"value\":{\"ok\":false,\"error\":\"denied\"}}]", null);

    try runner.begin(alloc,
        \\const first=tools.call('first',{});
        \\const second=Promise.resolve().then(()=>tools.call('second',{}));
        \\return await Promise.all([first,second]);
    );
    try expect_pending(&runner, &.{ .{ .name = "first" }, .{ .name = "second" } });
    try runner.@"resume"(&.{ "{\"value\":1}", "{\"value\":2}" });
    try expect_finished(&runner, "[{\"value\":1},{\"value\":2}]", null);
}

test "javascript thenable arguments and serialization errors are rejected before any request" {
    for ([_][]const u8{
        "const p=tools.call('first',{}); tools.call('second',{value:p});",
        "tools.call('second',{value:Promise.resolve(1)});",
        "tools.call('second',{value:{then(){}}});",
        "tools.call('second',{toJSON(){return {value:{then(){}}}}});",
    }) |source| try expect_failure(source, "await the tool result before passing it as an argument");

    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\let serializations=0, caught=0, type_error=false;
        \\try {tools.call('effect',{toJSON(){serializations++; throw 'invalid args'}})} catch {caught++}
        \\try {tools.call('effect',{value:{then(){}}})} catch (e) {type_error = e instanceof TypeError}
        \\return {serializations,caught,type_error};
    );
    try expect_finished(&runner, "{\"serializations\":1,\"caught\":1,\"type_error\":true}", null);
}

test "javascript failure discards issued unsent calls with an exact count excluding executed requests" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "tools.call('first',{}); tools.call('second',{}); throw new Error('stop');");
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "stop") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.failed.message, "; 2 issued tool calls were not executed"));
    try std.testing.expect(runner.poll() == .failed);
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{ "{}", "{}" }));

    var resumed = try Kernel.init(alloc, null);
    defer resumed.deinit();
    try resumed.begin(alloc,
        \\await tools.call('executed',{});
        \\tools.call('discarded',{});
        \\throw new Error('stop after resume');
    );
    try std.testing.expect(resumed.poll() == .pending);
    try resumed.@"resume"(&.{"{}"});
    try expect_failed_suffix(&resumed, "; 1 issued tool calls were not executed");
}

test "javascript host envelope settlement ignores inherited then accessors and keeps own then fields as data" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\let getter_hits=0;
        \\Object.defineProperty(Object.prototype,'then',{configurable:true,get(){
        \\  getter_hits++;
        \\  tools.call('unexpected',{}).then(()=>{});
        \\  return undefined;
        \\}});
        \\const first = await tools.call('first',{});
        \\const second = await tools.call('second',{value:first.value});
        \\const third = await tools.call('third',{});
        \\return Object.assign(Object.create(null),{
        \\  getter_hits,first:first.value,second:second.value,third,
        \\  null_proto:Object.getPrototypeOf(first) === null
        \\});
    );
    try expect_pending(&runner, &.{.{ .name = "first" }});
    try runner.@"resume"(&.{"{\"value\":1}"});
    try expect_pending(&runner, &.{.{ .name = "second", .args = "{\"value\":1}" }});
    try runner.@"resume"(&.{"{\"value\":2}"});
    try expect_pending(&runner, &.{.{ .name = "third" }});
    try runner.@"resume"(&.{"{\"then\":{\"value\":3},\"nested\":{\"ok\":true}}"});
    try expect_finished(&runner, "{\"getter_hits\":0,\"first\":1,\"second\":2,\"third\":{\"then\":{\"value\":3},\"nested\":{\"ok\":true}},\"null_proto\":true}", null);
}

test "javascript eager calls use captured intrinsics and reject reentrant accessors" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\Promise.prototype.then = () => {throw 'replaced then'};
        \\Reflect.apply = () => {throw 'replaced apply'};
        \\Object.freeze = () => {throw 'replaced freeze'};
        \\Object.defineProperty(Promise.prototype,'constructor',{get(){throw 'constructor accessor'}});
        \\const r = await tools.call('effect',{});
        \\return r.value;
    );
    try expect_pending(&runner, &.{.{ .name = "effect" }});
    try runner.@"resume"(&.{"{\"value\":7}"});
    try expect_finished(&runner, "7", null);

    try expect_failure(
        \\await tools.call('first',{get value(){
        \\  try {tools.call('unexpected',{}).then(()=>{})} catch {}
        \\  return 1;
        \\}});
    , "Reentrant");
    try expect_failure("await tools.call('x', {toJSON(){tools.call('y',{}).then(()=>{});return {}}});", "Reentrant");
    try expect_failure("await tools.call('x', {toJSON(){Promise.resolve(tools.call('y',{}));return {}}});", "Reentrant");
    try expect_failure("console.log({toJSON(){console.log('nested');return {}}});", "Reentrant");
    try expect_failure("return {toJSON(){tools.call('x',{}).then(()=>{});return {}}};", "Reentrant");
}

test "javascript host APIs and dynamic source constructors are absent" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\return ['std','os','load','loadScript','require','process','fetch','XMLHttpRequest',
        \\ 'Worker','setTimeout','setInterval','readFile','writeFile','eval','Function',
        \\ 'SharedArrayBuffer','Atomics','performance'].every(k => typeof globalThis[k] === 'undefined') &&
        \\ typeof Date === 'function' && typeof Uint32Array === 'function' && typeof Int32Array === 'function' &&
        \\ new Int32Array([1, -2])[1] === -2 && new Date(0).toISOString() === '1970-01-01T00:00:00.000Z' &&
        \\ [function(){},async function(){},function*(){},async function*(){}].every(f => f.constructor === undefined);
    );
    try expect_finished(&runner, "true", null);
    try runner.beginWithInputs(alloc, "return inputs.snippet;", "{\"snippet\":\"``param`` ${x} \\\\n\"}");
    try expect_finished(&runner, "\"``param`` ${x} \\\\n\"", null);
    try runner.begin(alloc, "return Object.keys(inputs).length;");
    try expect_finished(&runner, "0", null);
    try expect_failure("await import('std');", null);
    try expect_failure("await import('file:///etc/passwd');", null);
    try expect_failure("eval('1+2');", null);
    try expect_failure("(()=>{}).constructor('return 1')();", null);
}

test "javascript invalid source rejected promises and invalid requests fail" {
    try expect_failure("const = ;", null);
    try expect_failure("throw 'explicit failure';", "explicit failure");
    try expect_failure("throw new Error('useful error');", "useful error");
    try expect_failure("const e = new Error(); Object.defineProperty(e, 'message', {get(){while(true){}}}); throw e;", "JavaScript exception");
    try expect_failure("await Promise.reject('rejected');", "rejected");
    try expect_failure("await new Promise(() => {});", "Dangling");
    try expect_failure("Promise.reject('unhandled'); return 1;", "Unhandled");
    try expect_failure("await tools.call('x', []);", null);
    try expect_failure("await tools.call('', {});", null);
    try expect_failure("await tools.call('x\\0y', {});", null);
    try expect_failure("await tools.call('x', {toJSON(){return 3}});", null);
}

const log_marker = "\n[logs truncated at 64 KiB]\n";

fn expect_truncated_logs(logs: []const u8) !void {
    try std.testing.expect(logs.len <= js.limits.logs_bytes);
    try std.testing.expect(std.mem.endsWith(u8, logs, log_marker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, log_marker));
}

test "javascript source and output byte limits and logs truncate without failing" {
    const source = try alloc.alloc(u8, js.limits.source_bytes + 1);
    defer alloc.free(source);
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try std.testing.expectError(error.SourceLimit, kernel.begin(alloc, source));
    try expect_action(&kernel, "return 1;", "1");
    try expect_failure("return 'x'.repeat(262144);", "output limit");
    try expect_failure("await tools.call('x',{x:'x'.repeat(262144)});", "output limit");

    for ([_][]const u8{
        "console.log('x'.repeat(65536)); console.log('dropped'); return 1;",
        "try { console.log('x'.repeat(100000)) } catch {} return 1;",
        "console.log('x'.repeat(65535)); console.log(); return 1;",
        "console.log('x'.repeat(65507) + '\\u00e9'.repeat(100)); return 1;",
    }) |logged| {
        try kernel.begin(alloc, logged);
        const result = kernel.poll();
        try std.testing.expect(result == .finished);
        try std.testing.expectEqualStrings("1", result.finished.observation);
        try expect_truncated_logs(result.finished.logs);
        try std.testing.expect(std.unicode.utf8ValidateSlice(result.finished.logs));
        try std.testing.expect(std.mem.find(u8, result.finished.logs, "dropped") == null);
    }
    try kernel.begin(alloc, "console.log('fresh'); return 2;");
    try expect_finished(&kernel, "2", "fresh\n");

    try kernel.begin(alloc,
        \\console.log('x'.repeat(40000));
        \\await tools.call('checkpoint', {});
        \\console.log('y'.repeat(40000));
        \\return 3;
    );
    try expect_pending(&kernel, &.{.{ .name = "checkpoint" }});
    try kernel.@"resume"(&.{"{}"});
    const resumed = kernel.poll();
    try std.testing.expect(resumed == .finished);
    try std.testing.expectEqualStrings("3", resumed.finished.observation);
    try expect_truncated_logs(resumed.finished.logs);
}

test "javascript RegExp literals and constructor work" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try expect_action(&kernel,
        \\const m = /(\w+)\.zig$/.exec('src/main.zig');
        \\return [m[1], new RegExp('a+', 'g').test('caab'), 'a1b22'.replace(/\d+/g, '#'), 'x,y'.split(/,/)];
    , "[\"main\",true,\"a#b#\",[\"x\",\"y\"]]");
}

test "javascript catastrophic RegExp backtracking hits the compute limit" {
    try test_tier.requireSlow();
    try expect_failure("/^(a+)+$/.test('a'.repeat(40) + 'b'); return 1;", "compute limit");
    try expect_failure("try { /^(a|a)*$/.test('a'.repeat(40) + 'b') } catch {} return 1;", "compute limit");
}

test "javascript llm helpers accept path keyed items" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\const items = [{path:'a.zig', text:'A'}, {id:7, path:'ignored', text:'B'}];
        \\const mapped = await llm.map(items, 'Summarize', {type:'string'});
        \\const filtered = await llm.filter([{path:'a.zig', text:'A'}], 'Relevant?');
        \\return {mapped, filtered};
    );
    try expect_pending(&kernel, &.{
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"A\",\"schema\":{\"type\":\"string\"}}" },
        .{ .name = "ask_model", .args = "{\"prompt\":\"Summarize\",\"input\":\"B\",\"schema\":{\"type\":\"string\"}}" },
    });
    try kernel.@"resume"(&.{ "{\"ok\":true,\"result\":{\"json\":\"x\"}}", "{\"ok\":true,\"result\":{\"json\":\"y\"}}" });
    try expect_pending(&kernel, &.{.{ .name = "ask_model" }});
    try kernel.@"resume"(&.{"{\"ok\":true,\"result\":{\"json\":{\"match\":true,\"reason\":\"yes\"}}}"});
    try expect_finished(&kernel, "{\"mapped\":[{\"id\":\"a.zig\",\"ok\":true,\"data\":\"x\"},{\"id\":7,\"ok\":true,\"data\":\"y\"}]," ++
        "\"filtered\":{\"matches\":[{\"id\":\"a.zig\",\"reason\":\"yes\"}],\"failed\":[]}}", null);
    try expect_failure("await llm.map([{text:'A'}], 'Summarize', {});", "{path, text}");
}

test "javascript invalid result envelopes leave the whole batch available for retry" {
    var single = try Kernel.init(alloc, null);
    defer single.deinit();
    try single.begin(alloc, "return await tools.call('x',{});");
    try expect_pending(&single, &.{.{ .name = "x" }});
    for ([_][]const u8{ "bad", "null", "[]" }) |invalid| {
        try std.testing.expectError(error.InvalidEnvelope, single.@"resume"(&.{invalid}));
    }
    try expect_pending(&single, &.{.{ .name = "x" }});
    try single.@"resume"(&.{"{\"value\":2}"});
    try expect_finished(&single, "{\"value\":2}", null);

    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\const a=tools.call('first',{}), b=tools.call('second',{});
        \\const first=await a;
        \\const second=await b;
        \\return [first.value,second.value];
    );
    const batch = [_]Call{ .{ .name = "first" }, .{ .name = "second" } };
    try expect_pending(&runner, &batch);
    try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{}));
    try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{"{}"}));
    try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{ "{}", "{}", "{}" }));
    for ([_][]const u8{ "bad", "null", "[]" }) |invalid| {
        try std.testing.expectError(error.InvalidEnvelope, runner.@"resume"(&.{ "{\"value\":99}", invalid }));
    }
    const big = try alloc.alloc(u8, js.limits.result_bytes + 1);
    defer alloc.free(big);
    try std.testing.expectError(error.ResultLimit, runner.@"resume"(&.{ "{\"value\":99}", big }));
    try expect_pending(&runner, &batch);
    try runner.@"resume"(&.{ "{\"value\":1}", "{\"value\":2}" });
    try expect_finished(&runner, "[1,2]", null);
}

test "javascript queued overflow exposes prefixes of sixteen before running resumed jobs" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc,
        \\const calls=[];
        \\for(let n=0;n<33;n++) calls.push(tools.call('original',{n}));
        \\const after=calls[0].then(()=>tools.call('after',{}));
        \\const results=await Promise.all(calls);
        \\await after;
        \\return results.length;
    );
    var issued: usize = 0;
    for ([_]usize{ 16, 16, 1 }) |count| {
        try expect_numbered_batch(&runner, "original", issued, count);
        try runner.@"resume"(ok_envelopes[0..count]);
        issued += count;
    }
    try expect_pending(&runner, &.{.{ .name = "after" }});
    try runner.@"resume"(&.{"{}"});
    try expect_finished(&runner, "33", null);
}

test "javascript tool call limit fails eagerly and cumulatively across awaits" {
    var eager = try Kernel.init(alloc, null);
    defer eager.deinit();
    try eager.begin(alloc, "for(let n=0;n<65;n++) tools.call('effect',{});");
    const result = eager.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "tool call limit") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.failed.message, "; 64 issued tool calls were not executed"));

    var awaited = try Kernel.init(alloc, null);
    defer awaited.deinit();
    try awaited.begin(alloc, "while(true) await tools.call('x',{});");
    for (0..js.limits.tool_calls) |_| {
        try expect_pending(&awaited, &.{.{ .name = "x" }});
        try awaited.@"resume"(&.{"{}"});
    }
    try expect_failed(&awaited, "tool call limit");
}

test "javascript heap stack compute and job budgets are bounded and cumulative across suspensions" {
    try test_tier.requireSlow();
    try expect_failure("const a=[]; while(true) a.push('x'.repeat(10000));", null);
    try expect_failure("while(true) {}", "compute limit");
    try expect_failure("function f(){f()} f();", "Maximum call stack size exceeded");
    try expect_failure("while(true) await Promise.resolve();", "limit");

    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "const d = tools.call('effect',{}); while(true) await d;");
    try std.testing.expect(runner.poll() == .pending);
    try runner.@"resume"(&.{"{}"});
    try expect_failed(&runner, "limit");

    var suspended = try Kernel.init(alloc, null);
    defer suspended.deinit();
    try suspended.begin(alloc,
        \\for(let n=0;n<64;n++) {
        \\  await tools.call('x',{});
        \\  for(let i=0;i<300;i++) await Promise.resolve();
        \\}
    );
    var calls: usize = 0;
    const result = while (true) {
        const polled = suspended.poll();
        if (polled != .pending) break polled;
        calls += 1;
        try suspended.@"resume"(&.{"{}"});
    };
    try std.testing.expect(result == .failed);
    try std.testing.expect(calls > 1 and calls <= js.limits.tool_calls);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "job limit") != null);
}

test "javascript cancellation before evaluation permits reuse but pending continuations lose the kernel" {
    var flag = std.atomic.Value(bool).init(true);
    var kernel = try Kernel.init(alloc, &flag);
    defer kernel.deinit();
    try kernel.begin(alloc, "while(true) {}");
    try expect_failed(&kernel, "cancelled");
    try std.testing.expect(!kernel.lost());
    flag.store(false, .release);
    try expect_action(&kernel, "state.n = 1; return state.n;", "1");
    try std.testing.expect(!kernel.lost());
    try kernel.begin(alloc, "state.n = 1; await tools.call('x',{}); state.n = 2; while(true) {}");
    try std.testing.expect(kernel.poll() == .pending);
    flag.store(true, .release);
    try kernel.@"resume"(&.{"{}"});
    try expect_failed(&kernel, "cancelled");
    try std.testing.expect(kernel.lost());
    flag.store(false, .release);
    try std.testing.expectError(error.KernelLost, kernel.begin(alloc, "return state.n;"));
}

test "javascript cancellation while batches are pending discards only unexposed requests" {
    var flag = std.atomic.Value(bool).init(false);
    var runner = try Kernel.init(alloc, &flag);
    defer runner.deinit();
    try runner.begin(alloc, "await Promise.all([tools.call('first',{}),tools.call('second',{})]);");
    try expect_pending(&runner, &.{ .{ .name = "first" }, .{ .name = "second" } });
    flag.store(true, .release);
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "cancelled") != null);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "issued tool calls were not executed") == null);
    try std.testing.expectError(error.NoPendingToolCall, runner.@"resume"(&.{ "{}", "{}" }));

    flag.store(false, .release);
    var overflow = try Kernel.init(alloc, &flag);
    defer overflow.deinit();
    try overflow.begin(alloc,
        \\const calls=[];
        \\for(let i=0;i<33;i++) calls.push(tools.call('queued',{n:i}));
        \\await Promise.all(calls);
    );
    try expect_numbered_batch(&overflow, "queued", 0, js.limits.batch_calls);
    flag.store(true, .release);
    try expect_failed_suffix(&overflow, "; 17 issued tool calls were not executed");
}

test "javascript cancellation interrupts active computation" {
    var flag = std.atomic.Value(bool).init(false);
    var runner = try Kernel.init(alloc, &flag);
    defer runner.deinit();
    try runner.begin(alloc, "while(true) {}");
    var observation: native.TestCancelObservation = .{};
    native.TestCancelObservation.active = &observation;
    defer native.TestCancelObservation.active = null;
    const Cancel = struct {
        flag: *std.atomic.Value(bool),
        observation: *native.TestCancelObservation,
        wait_error: ?std.Io.Event.WaitTimeoutError = null,

        fn run(self: *@This()) void {
            self.observation.consulted.waitTimeout(std.testing.io, .{
                .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
            }) catch |err| {
                self.wait_error = err;
            };
            self.flag.store(true, .release);
            self.observation.cancel_published.set(std.testing.io);
        }
    };
    var cancel: Cancel = .{ .flag = &flag, .observation = &observation };
    const result = poll: {
        const thread = try std.Thread.spawn(.{}, Cancel.run, .{&cancel});
        defer thread.join();
        break :poll runner.poll();
    };
    if (cancel.wait_error) |err| return err;
    if (observation.wait_error) |err| return err;
    try std.testing.expect(result == .failed);
    try std.testing.expect(std.mem.find(u8, result.failed.message, "cancelled") != null);
}

test "javascript deinit releases a suspended promise" {
    var runner = try Kernel.init(alloc, null);
    defer runner.deinit();
    try runner.begin(alloc, "await tools.call('x',{});");
    try std.testing.expect(runner.poll() == .pending);
    runner.deinit();
    runner.deinit();
}

test "javascript live state globals closures and bindings persist between actions and kernels start empty" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\if (Object.getPrototypeOf(state) !== Object.prototype || Object.keys(state).length !== 0) throw 'not empty plain state';
        \\globalThis.counter = 1;
        \\let captured = 40;
        \\let local = 1; const fixed = 2; var scoped = 3;
        \\state.read = () => local + fixed + scoped;
        \\state.next = () => ++captured;
        \\state.self = state;
        \\state.big = 'x'.repeat(300000);
        \\return state.next();
    );
    try expect_finished(&kernel, "41", null);
    try expect_action(&kernel,
        \\counter++;
        \\return {counter, next:state.next(), cycle:state.self === state, size:state.big.length,
        \\  missing:[typeof local, typeof fixed, typeof scoped], captured:state.read()};
    , "{\"counter\":2,\"next\":42,\"cycle\":true,\"size\":300000,\"missing\":[\"undefined\",\"undefined\",\"undefined\"],\"captured\":6}");
    try expect_action(&kernel,
        \\let local = 10; const fixed = 20; var scoped = 30;
        \\return {current:local + fixed + scoped, captured:state.read()};
    , "{\"current\":60,\"captured\":6}");
    try std.testing.expect(!kernel.lost());

    for ([_][]const u8{
        "state = 3; return state;",
        "state = {toJSON(){throw 'state must not be encoded'}}; return 1;",
        "delete globalThis.state; return 1;",
    }) |source| {
        try kernel.begin(alloc, source);
        try std.testing.expect(kernel.poll() == .finished);
    }
    try expect_action(&kernel, "return typeof state;", "\"undefined\"");

    var fresh = try Kernel.init(alloc, null);
    defer fresh.deinit();
    try expect_action(&fresh, "return {counter:typeof counter, keys:Object.keys(state)};", "{\"counter\":\"undefined\",\"keys\":[]}");
}

test "javascript failed actions preserve mutations and logs without rollback" {
    try test_tier.requireSlow();
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    for ([_][]const u8{
        "state.n = 1; globalThis.saved = () => state.n; console.log('before failure'); throw 'stop';",
        "state.n = 2; console.log('before failure'); return 'x'.repeat(262144);",
        "state.n = 3; console.log('before failure'); while(true) {}",
        "state.n = 4; console.log('before failure'); for(let n=0;n<65;n++) tools.call('discarded',{});",
    }, 1..) |source, n| {
        try kernel.begin(alloc, source);
        const failure = kernel.poll();
        try std.testing.expect(failure == .failed);
        try std.testing.expectEqualStrings("before failure\n", failure.failed.logs);
        try std.testing.expect(!kernel.lost());
        const expected = try std.fmt.allocPrint(alloc, "{d}", .{n});
        defer alloc.free(expected);
        try kernel.begin(alloc, "return saved();");
        try expect_finished(&kernel, expected, "");
    }
}

test "javascript state and resolved tool handles survive suspension and busy begin is rejected" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\state.n = 1;
        \\state.handle = tools.call('probe', {});
        \\state.reply = await state.handle;
        \\state.n++;
    );
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "state.n = 99;"));
    try std.testing.expect(kernel.poll() == .pending);
    try std.testing.expectError(error.Busy, kernel.begin(alloc, "state.n = 99;"));
    try kernel.@"resume"(&.{"{\"ok\":true}"});
    try std.testing.expect(kernel.poll() == .finished);
    try expect_action(&kernel, "return {n:state.n, same:await state.handle === state.reply, ok:state.reply.ok};", "{\"n\":2,\"same\":true,\"ok\":true}");
    try std.testing.expect(!kernel.lost());
}

test "javascript call log and microtask budgets reset for every action" {
    try test_tier.requireSlow();
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    for (0..3) |_| {
        try kernel.begin(alloc,
            \\console.log('x'.repeat(40000));
            \\for(let i=0;i<6000;i++) await Promise.resolve();
            \\for(let n=0;n<64;n++) tools.call('effect',{n});
            \\return 64;
        );
        for (0..js.limits.tool_calls / js.limits.batch_calls) |batch| {
            try expect_numbered_batch(&kernel, "effect", batch * js.limits.batch_calls, js.limits.batch_calls);
            try kernel.@"resume"(&ok_envelopes);
        }
        const result = kernel.poll();
        try std.testing.expect(result == .finished);
        try std.testing.expectEqualStrings("64", result.finished.observation);
        try std.testing.expectEqual(@as(usize, 40001), result.finished.logs.len);
        try std.testing.expect(!kernel.lost());
    }
}

test "javascript failed actions poison stored unexecuted handles without running callbacks" {
    var kernel = try Kernel.init(alloc, null);
    defer kernel.deinit();
    try kernel.begin(alloc,
        \\state.n = 1;
        \\state.pending = tools.call('discarded', {});
        \\state.pending.then(() => {
        \\  state.n = 99;
        \\  console.log('stale');
        \\  tools.call('stale', {});
        \\});
        \\throw 'stop';
    );
    try expect_failed_suffix(&kernel, "; 1 issued tool calls were not executed");
    try std.testing.expect(!kernel.lost());
    for (0..2) |_| {
        try kernel.begin(alloc,
            \\try {await state.pending; return 'unexpected success'}
            \\catch (e) {return {message:e.message, n:state.n}}
        );
        try expect_finished(&kernel, "{\"message\":\"tool call was not executed: its action failed\",\"n\":1}", "");
        try std.testing.expect(!kernel.lost());
    }
}

test "javascript dangling stored and undrainable promise work loses the kernel instead of leaking into later actions" {
    try test_tier.requireSlow();
    var dangling = try Kernel.init(alloc, null);
    defer dangling.deinit();
    try dangling.begin(alloc,
        \\state.n = 1;
        \\await new Promise(resolve => {state.release = resolve});
        \\state.n = 99;
        \\await tools.call('stale', {});
        \\console.log('stale');
    );
    try expect_failed(&dangling, "Dangling");
    try std.testing.expect(dangling.lost());
    try std.testing.expectError(error.KernelLost, dangling.begin(alloc, "state.release(); return state.n;"));

    var stored = try Kernel.init(alloc, null);
    defer stored.deinit();
    try stored.begin(alloc,
        \\state.pending = new Promise(resolve => {state.release = resolve});
        \\state.pending.then(() => {
        \\  console.log('stale');
        \\  tools.call('stale', {});
        \\});
        \\return 'body returned';
    );
    try std.testing.expect(stored.poll() != .pending);
    try std.testing.expect(stored.lost());
    try std.testing.expectError(error.KernelLost, stored.begin(alloc, "state.release(); return 1;"));

    var spinning = try Kernel.init(alloc, null);
    defer spinning.deinit();
    try spinning.begin(alloc, "globalThis.spin = () => Promise.resolve().then(spin); spin(); return 1;");
    try std.testing.expect(spinning.poll() == .failed);
    try std.testing.expect(spinning.lost());
    try std.testing.expectError(error.KernelLost, spinning.begin(alloc, "return 2;"));
    try std.testing.expect(spinning.poll() == .failed);
}
