//! L4 visual sandbox: runs a visual script's `init`, `reduce`, and `view` as
//! pure functions in a fresh, bounded QuickJS-ng runtime per call (see
//! src/core/execution/javascript/visual_bridge.c). The only capability is the
//! synchronous `ctx.query(source, opts)` callback into the snapshot store.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const store = @import("store.zig");

// Must match javascript/runner.zig and build.zig supportsJavascriptEngine.
pub const supported = (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

pub const SandboxError = error{
    SandboxUnsupported,
    SyntaxError,
    RuntimeError,
    Timeout,
    OutOfMemory,
    OutputLimit,
    InvalidArgument,
};

/// Optional `ctx.query` implementation. The callback returns JSON owned by
/// the passed allocator; any error surfaces to the script as an exception.
pub const QueryCallback = struct {
    ctx: ?*anyopaque = null,
    query_fn: ?*const fn (?*anyopaque, Allocator, []const u8, []const u8) anyerror![]u8 = null,
};

/// Both slices are owned by the allocator passed to evalInit/evalReduce.
pub const EvalOutput = struct {
    state_json: []u8,
    scene_json: []u8,

    pub fn deinit(self: *EvalOutput, alloc: Allocator) void {
        alloc.free(self.state_json);
        alloc.free(self.scene_json);
        self.* = undefined;
    }
};

/// Runs `init(ctx)` (or adopts `initial_state_json`, default `{}`, when the
/// script has no init) and then `view(state, ctx)`.
pub fn evalInit(alloc: Allocator, source: []const u8, initial_state_json: ?[]const u8, query: QueryCallback) SandboxError!EvalOutput {
    return evalMode(alloc, source, .init, initial_state_json, null, query);
}

/// Runs `reduce(state, event, ctx)` (state is kept when the script has no
/// reduce) and then `view(nextState, ctx)`.
pub fn evalReduce(alloc: Allocator, source: []const u8, state_json: []const u8, event_json: []const u8, query: QueryCallback) SandboxError!EvalOutput {
    return evalMode(alloc, source, .reduce, state_json, event_json, query);
}

/// Adapter for the visual store. Script failures become `.err` messages; only
/// Zig allocation failure is returned as an error.
pub fn runner() store.SandboxRunner {
    return .{ .ctx = null, .eval_fn = evalRequest };
}

fn evalRequest(ctx: ?*anyopaque, alloc: Allocator, req: store.SandboxRequest) Allocator.Error!store.SandboxOutput {
    _ = ctx;
    if (comptime !supported) return .{ .err = try alloc.dupe(u8, "visual scripts are unsupported on this platform") };
    var hook = req.query;
    var bridge: QueryBridge = .{ .alloc = alloc, .ctx = &hook, .call = storeQuery };
    const mode: Mode = switch (req.mode) {
        .init => .init,
        .reduce => .reduce,
        .view => .view,
    };
    return switch (try run(alloc, req.source, mode, req.state_json, req.event_json, req.shared_state_json, &bridge)) {
        .ok => |json| .{ .ok = json },
        .failed => |failed| .{ .err = failed.message },
    };
}

fn storeQuery(ctx: ?*anyopaque, alloc: Allocator, source: []const u8, opts_json: []const u8) anyerror![]u8 {
    const hook: *const store.QueryHook = @ptrCast(@alignCast(ctx.?));
    return hook.queryJson(alloc, source, opts_json);
}

const Mode = enum(c_int) { init = 0, reduce = 1, view = 2 };

const native = if (supported) struct {
    const Result = extern struct {
        ok: c_int,
        error_code: c_int,
        json_out: ?[*]u8,
        json_len: usize,
        error_msg: ?[*:0]u8,
    };
    const QueryFn = *const fn (?*anyopaque, [*:0]const u8, [*:0]const u8, *usize) callconv(.c) ?[*]u8;
    const FreeFn = *const fn (?*anyopaque, ?[*]u8, usize) callconv(.c) void;

    extern fn reirin_visual_js_eval_ex(
        source: [*]const u8,
        source_len: usize,
        mode: c_int,
        state_json: ?[*]const u8,
        state_len: usize,
        event_json: ?[*]const u8,
        event_len: usize,
        shared_json: ?[*]const u8,
        shared_len: usize,
        query_fn: ?QueryFn,
        query_free_fn: ?FreeFn,
        query_ctx: ?*anyopaque,
    ) Result;
    extern fn reirin_visual_js_result_free(res: *Result) void;
} else struct {};

/// Bridges the C query ABI to a Zig callback. The C side parses the buffer as
/// JSON in place, so it carries one extra NUL byte past `out_len`.
const QueryBridge = struct {
    alloc: Allocator,
    ctx: ?*anyopaque,
    call: *const fn (?*anyopaque, Allocator, []const u8, []const u8) anyerror![]u8,

    fn query(opaque_ptr: ?*anyopaque, source: [*:0]const u8, opts_json: [*:0]const u8, out_len: *usize) callconv(.c) ?[*]u8 {
        const self: *QueryBridge = @ptrCast(@alignCast(opaque_ptr.?));
        const json = self.call(self.ctx, self.alloc, std.mem.span(source), std.mem.span(opts_json)) catch return null;
        const terminated = self.alloc.realloc(json, json.len + 1) catch {
            self.alloc.free(json);
            return null;
        };
        terminated[json.len] = 0;
        out_len.* = json.len;
        return terminated.ptr;
    }

    fn free(opaque_ptr: ?*anyopaque, ptr: ?[*]u8, len: usize) callconv(.c) void {
        const self: *QueryBridge = @ptrCast(@alignCast(opaque_ptr.?));
        self.alloc.free(ptr.?[0 .. len + 1]);
    }
};

const Outcome = union(enum) {
    /// Envelope `{"state":...,"scene":...}` owned by the caller's allocator.
    ok: []u8,
    failed: struct { err: SandboxError, message: []u8 },
};

fn run(alloc: Allocator, source: []const u8, mode: Mode, state_json: ?[]const u8, event_json: ?[]const u8, shared_json: ?[]const u8, bridge: ?*QueryBridge) Allocator.Error!Outcome {
    var res = native.reirin_visual_js_eval_ex(
        source.ptr,
        source.len,
        @intFromEnum(mode),
        if (state_json) |json| json.ptr else null,
        if (state_json) |json| json.len else 0,
        if (event_json) |json| json.ptr else null,
        if (event_json) |json| json.len else 0,
        if (shared_json) |json| json.ptr else null,
        if (shared_json) |json| json.len else 0,
        if (bridge != null) QueryBridge.query else null,
        if (bridge != null) QueryBridge.free else null,
        bridge,
    );
    defer native.reirin_visual_js_result_free(&res);
    if (res.ok != 0) return .{ .ok = try alloc.dupe(u8, res.json_out.?[0..res.json_len]) };
    const message = if (res.error_msg) |text| std.mem.span(text) else "visual sandbox failed";
    const err: SandboxError = switch (res.error_code) {
        1 => error.SyntaxError,
        2 => error.RuntimeError,
        3 => error.Timeout,
        4 => error.OutOfMemory,
        5 => error.OutputLimit,
        else => error.InvalidArgument,
    };
    return .{ .failed = .{ .err = err, .message = try alloc.dupe(u8, message) } };
}

fn evalMode(alloc: Allocator, source: []const u8, mode: Mode, state_json: ?[]const u8, event_json: ?[]const u8, query: QueryCallback) SandboxError!EvalOutput {
    if (comptime !supported) return error.SandboxUnsupported;
    var bridge: QueryBridge = undefined;
    const bridge_ptr: ?*QueryBridge = if (query.query_fn) |call| blk: {
        bridge = .{ .alloc = alloc, .ctx = query.ctx, .call = call };
        break :blk &bridge;
    } else null;
    switch (try run(alloc, source, mode, state_json, event_json, "{}", bridge_ptr)) {
        .ok => |json| {
            defer alloc.free(json);
            return splitEnvelope(alloc, json);
        },
        .failed => |failed| {
            alloc.free(failed.message);
            return failed.err;
        },
    }
}

/// The bridge emits `{"state":<json>,"scene":<json>[,...]}` with no
/// whitespace, so scanning each value isolates `state` and `scene`.
fn splitEnvelope(alloc: Allocator, json: []const u8) SandboxError!EvalOutput {
    const state_prefix = "{\"state\":";
    const scene_prefix = ",\"scene\":";
    if (!std.mem.startsWith(u8, json, state_prefix) or !std.mem.endsWith(u8, json, "}")) return error.RuntimeError;
    const body = json[state_prefix.len .. json.len - 1];
    var scanner = std.json.Scanner.initCompleteInput(alloc, body);
    defer scanner.deinit();
    scanner.skipValue() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.RuntimeError,
    };
    const rest = body[scanner.cursor..];
    if (!std.mem.startsWith(u8, rest, scene_prefix)) return error.RuntimeError;
    const scene_body = rest[scene_prefix.len..];
    var scene_scanner = std.json.Scanner.initCompleteInput(alloc, scene_body);
    defer scene_scanner.deinit();
    scene_scanner.skipValue() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.RuntimeError,
    };
    const state_json = try alloc.dupe(u8, body[0..scanner.cursor]);
    errdefer alloc.free(state_json);
    return .{ .state_json = state_json, .scene_json = try alloc.dupe(u8, scene_body[0..scene_scanner.cursor]) };
}

const test_tier = @import("test_tier");

fn requireEngine() !void {
    if (comptime !supported) return test_tier.skip(.platform_unsupported, "QuickJS-ng is not linked on this target");
}

const counter_view =
    \\function view(state, ctx) {
    \\  return { type: "stack", children: [
    \\    { type: "text", id: "label", text: "step " + state.step },
    \\    { type: "controls", items: [{ kind: "stepper", id: "s", step: state.step, playing: state.playing,
    \\      action: { kind: "dispatch", event: "step" } }] },
    \\  ] };
    \\}
;
const counter_reduce =
    \\function reduce(state, event, ctx) {
    \\  if (event.type === "step") return { ...state, step: state.step + 1 };
    \\  if (event.type === "toggle") return { ...state, playing: !state.playing };
    \\  return state;
    \\}
;
const counter_init = "function init(ctx) { return { step: 0, playing: false }; }\n";

fn expectScene(output: EvalOutput, comptime state: []const u8, comptime step: []const u8, comptime playing: []const u8) !void {
    try std.testing.expectEqualStrings(state, output.state_json);
    try std.testing.expectEqualStrings(
        "{\"type\":\"stack\",\"children\":[{\"type\":\"text\",\"id\":\"label\",\"text\":\"step " ++ step ++ "\"}," ++
            "{\"type\":\"controls\",\"items\":[{\"kind\":\"stepper\",\"id\":\"s\",\"step\":" ++ step ++ ",\"playing\":" ++ playing ++
            ",\"action\":{\"kind\":\"dispatch\",\"event\":\"step\"}}]}]}",
        output.scene_json,
    );
}

test "visual sandbox steps and toggles a state machine in every script style" {
    try requireEngine();
    const alloc = std.testing.allocator;
    const scripts = [_][]const u8{
        counter_init ++ counter_reduce ++ counter_view,
        "export " ++ counter_init ++ "export " ++ counter_reduce ++ "\nexport " ++ counter_view,
        counter_init ++ counter_reduce ++ counter_view ++ "module.exports = { init, reduce, view };\n",
        "export default (() => {\n" ++ counter_init ++ counter_reduce ++ counter_view ++ "return { init, reduce, view };\n})();\n",
        "(() => {\n" ++ counter_init ++ counter_reduce ++ counter_view ++ "return { init, reduce, view };\n})();\n",
    };
    for (scripts) |script| {
        var initial = try evalInit(alloc, script, null, .{});
        defer initial.deinit(alloc);
        try expectScene(initial, "{\"step\":0,\"playing\":false}", "0", "false");

        var stepped = try evalReduce(alloc, script, initial.state_json, "{\"type\":\"step\"}", .{});
        defer stepped.deinit(alloc);
        try expectScene(stepped, "{\"step\":1,\"playing\":false}", "1", "false");

        var toggled = try evalReduce(alloc, script, stepped.state_json, "{\"type\":\"toggle\"}", .{});
        defer toggled.deinit(alloc);
        try expectScene(toggled, "{\"step\":1,\"playing\":true}", "1", "true");
    }

    // Without init the caller's state is adopted; without reduce it is kept.
    var adopted = try evalInit(alloc, counter_view, "{\"step\":4,\"playing\":true}", .{});
    defer adopted.deinit(alloc);
    try expectScene(adopted, "{\"step\":4,\"playing\":true}", "4", "true");
    var kept = try evalReduce(alloc, counter_view, adopted.state_json, "{\"type\":\"step\"}", .{});
    defer kept.deinit(alloc);
    try expectScene(kept, "{\"step\":4,\"playing\":true}", "4", "true");
}

const FakeSnapshots = struct {
    calls: usize = 0,
    last_opts: [128]u8 = undefined,
    last_opts_len: usize = 0,

    fn query(ctx: ?*anyopaque, alloc: Allocator, source: []const u8, opts_json: []const u8) anyerror![]u8 {
        const self: *FakeSnapshots = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        @memcpy(self.last_opts[0..opts_json.len], opts_json);
        self.last_opts_len = opts_json.len;
        if (!std.mem.eql(u8, source, "nodes")) return alloc.dupe(u8, "{\"error\":\"unknown source\"}");
        if (std.mem.find(u8, opts_json, "\"filter_value\":\"b\"") != null)
            return alloc.dupe(u8, "{\"total\":1,\"rows\":[{\"name\":\"b\",\"size\":2}]}");
        return alloc.dupe(u8, "{\"total\":2,\"rows\":[{\"name\":\"a\",\"size\":1},{\"name\":\"b\",\"size\":2}]}");
    }
};

test "visual sandbox ctx.query returns filtered snapshot rows to view synchronously" {
    try requireEngine();
    const alloc = std.testing.allocator;
    var snapshots: FakeSnapshots = .{};
    const query: QueryCallback = .{ .ctx = &snapshots, .query_fn = FakeSnapshots.query };
    const script =
        \\function view(state, ctx) {
        \\  const result = ctx.query("nodes", { filter_field: "name", filter_value: state.pick });
        \\  return { type: "table", columns: [{ key: "name", label: "Name" }], rows: result.rows };
        \\}
    ;
    var output = try evalInit(alloc, script, "{\"pick\":\"b\"}", query);
    defer output.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), snapshots.calls);
    try std.testing.expectEqualStrings("{\"filter_field\":\"name\",\"filter_value\":\"b\"}", snapshots.last_opts[0..snapshots.last_opts_len]);
    try std.testing.expectEqualStrings(
        "{\"type\":\"table\",\"columns\":[{\"key\":\"name\",\"label\":\"Name\"}],\"rows\":[{\"name\":\"b\",\"size\":2}]}",
        output.scene_json,
    );

    // A string opts argument passes through verbatim; each call is bounded.
    const capped = "function view(state, ctx) { for (let i = 0; i < 33; i++) ctx.query(\"nodes\", \"{}\"); return {}; }";
    snapshots.calls = 0;
    try std.testing.expectError(error.RuntimeError, evalInit(alloc, capped, null, query));
    try std.testing.expectEqual(@as(usize, 32), snapshots.calls);
    try std.testing.expectEqualStrings("{}", snapshots.last_opts[0..snapshots.last_opts_len]);
}

test "visual sandbox stops an infinite loop with a timeout" {
    try requireEngine();
    const alloc = std.testing.allocator;
    // Each call hits the 30 ms / 5000-interrupt C budget without reading a wall clock in the test.
    const scripts = [_][]const u8{
        "function view(state, ctx) { while (true) {} }",
        "function init(ctx) { for (;;) {} }\nfunction view(state, ctx) { return {}; }",
    };
    for (scripts) |script| {
        try std.testing.expectError(error.Timeout, evalInit(alloc, script, null, .{}));
    }
}

test "visual sandbox reports a memory bomb as out of memory and stays usable" {
    try requireEngine();
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.OutOfMemory, evalInit(
        alloc,
        "function view(state, ctx) { let a = []; while (1) a.push(new Array(100000).fill(1)); }",
        null,
        .{},
    ));
    try std.testing.expectError(error.OutOfMemory, evalInit(
        alloc,
        "function view(state, ctx) { let s = []; for (;;) s.push('x'.repeat(65536) + s.length); }",
        null,
        .{},
    ));
    var output = try evalInit(alloc, counter_init ++ counter_view, null, .{});
    defer output.deinit(alloc);
    try expectScene(output, "{\"step\":0,\"playing\":false}", "0", "false");
}

test "visual sandbox blocks dynamic code and ambient capability escapes" {
    try requireEngine();
    const alloc = std.testing.allocator;
    const escapes = [_][]const u8{
        "eval('1')",
        "Function('return this')()",
        "(() => {}).constructor('return this')()",
        "(function () {}).constructor('return this')()",
        "(function* () {}).constructor('yield 1')",
        "[].constructor.constructor('return this')()",
        "Object.getPrototypeOf(function () {}).constructor('return 1')()",
        "globalThis.eval('1')",
        "Date.now()",
        "new Date()",
        "Promise.resolve(1)",
        "setTimeout(() => {}, 0)",
        "require('fs')",
        "(async function () {}).constructor('return this')()",
        "(async function* () {}).constructor('yield 1')",
        "(async () => 1)().constructor.resolve(1)",
    };
    for (escapes) |escape| {
        var buffer: [256]u8 = undefined;
        const script = try std.fmt.bufPrint(&buffer, "function view(state, ctx) {{ return {{ type: 'text', text: String({s}) }}; }}", .{escape});
        try std.testing.expectError(error.RuntimeError, evalInit(alloc, script, null, .{}));
    }
    try std.testing.expectError(error.SyntaxError, evalInit(alloc, "function view( {", null, .{}));
    try std.testing.expectError(error.RuntimeError, evalInit(alloc, "Math.random = () => 1; function view() { return {}; }", null, .{}));
}

test "visual sandbox repeated evaluation yields identical JSON" {
    try requireEngine();
    const alloc = std.testing.allocator;
    const script =
        \\function init(ctx) {
        \\  return { seed: [Math.random(), Math.random(), Math.random()], hasDate: typeof Date !== "undefined", n: 0 };
        \\}
        \\function reduce(state, event, ctx) {
        \\  return { ...state, n: state.n + 1, roll: Math.random(), order: [...new Set(["b", "a", "b"])] };
        \\}
        \\function view(state, ctx) {
        \\  return { type: "kv", items: [{ key: "roll", value: String(Math.random()) }, { key: "n", value: String(state.n) }] };
        \\}
    ;
    var first = try evalInit(alloc, script, null, .{});
    defer first.deinit(alloc);
    var second = try evalInit(alloc, script, null, .{});
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings(first.state_json, second.state_json);
    try std.testing.expectEqualStrings(first.scene_json, second.scene_json);
    try std.testing.expect(std.mem.find(u8, first.state_json, "\"hasDate\":false") != null);

    var reduced_a = try evalReduce(alloc, script, first.state_json, "{\"type\":\"roll\"}", .{});
    defer reduced_a.deinit(alloc);
    var reduced_b = try evalReduce(alloc, script, second.state_json, "{\"type\":\"roll\"}", .{});
    defer reduced_b.deinit(alloc);
    try std.testing.expectEqualStrings(reduced_a.state_json, reduced_b.state_json);
    try std.testing.expectEqualStrings(reduced_a.scene_json, reduced_b.scene_json);
}
