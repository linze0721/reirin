//! Aggregates span lines from `telemetry.jsonl` for `reirin diagnostics`.
//! Log records are ignored; malformed or truncated records are counted and skipped.
//! Reports retain integer milliseconds (fractional durations are truncated) and
//! the established aggregate groups; unknown span names are kept verbatim.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const max_file_bytes: usize = 64 * 1024 * 1024;
const slowest_limit = 10;

const SpanTotal = struct {
    name: []const u8,
    count: u64,
    total_ms: u64,
    p50_ms: u64,
    max_ms: u64,
};

/// Time attribution for one turn. Parallel tools can overlap, so the parts may
/// exceed the wall time; idle is clamped at zero.
const TurnBreakdown = struct {
    turn: u64,
    agent: []const u8,
    wall_ms: u64,
    model_ms: u64 = 0,
    rejected_ms: u64 = 0,
    tool_ms: u64 = 0,
    other_ms: u64 = 0,
    idle_ms: u64 = 0,
    steps: u64 = 0,
    rejected_actions: u64 = 0,
};

const SlowSpan = struct {
    span: []const u8,
    agent: []const u8,
    turn: u64,
    step: u64,
    t: i64,
    ms: u64,
    /// `error.type` for a failed attempt, falling back to "error" when absent;
    /// successful spans use an empty string.
    status: []const u8 = "",
};

/// Every slice is owned by the arena.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    spans_read: u64 = 0,
    skipped_lines: u64 = 0,
    turn_wall_ms: u64 = 0,
    spans: []SpanTotal = &.{},
    turns: []TurnBreakdown = &.{},
    slowest: []SlowSpan = &.{},

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Span = struct {
    t: i64,
    ms: u64,
    span: []const u8,
    trace_id: [16]u8,
    turn: u64,
    step: u64,
    subagent: u64,
    agent: []const u8,
    outcome: []const u8,
    status: []const u8,
};

pub fn collect(alloc: Allocator, bytes: []const u8) !Report {
    var report = Report{ .arena = .init(alloc) };
    errdefer report.arena.deinit();
    const arena = report.arena.allocator();

    var spans: std.ArrayList(Span) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const span = (parseSpan(arena, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report.skipped_lines += 1;
                continue;
            },
        }) orelse continue;
        try spans.append(arena, span);
    }
    resolveAgents(spans.items);
    report.spans_read = spans.items.len;
    report.spans = try totalsByName(arena, spans.items);
    report.turns = try turnBreakdowns(arena, spans.items);
    for (spans.items) |span| {
        if (std.mem.eql(u8, span.span, "turn") and span.subagent == 0) report.turn_wall_ms +|= span.ms;
    }
    report.slowest = try slowestSpans(arena, spans.items);
    return report;
}

fn parseSpan(arena: Allocator, line: []const u8) !?Span {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    if (value != .object) return error.InvalidSpan;
    const object = value.object;
    const record_type = try string(object, "type");
    if (std.mem.eql(u8, record_type, "log")) return null;
    if (!std.mem.eql(u8, record_type, "span")) return error.InvalidSpan;

    const trace_id = try identifier(16, try string(object, "trace_id"));
    _ = try identifier(8, try string(object, "span_id"));
    const parent = object.get("parent_span_id") orelse return error.InvalidSpan;
    switch (parent) {
        .null => {},
        .string => |text| _ = try identifier(8, text),
        else => return error.InvalidSpan,
    }
    const events = object.get("events") orelse return error.InvalidSpan;
    if (events != .array) return error.InvalidSpan;
    const attributes = object.get("attrs") orelse return error.InvalidSpan;
    if (attributes != .object) return error.InvalidSpan;
    const attrs = attributes.object;
    const status = try string(object, "status");
    if (!std.mem.eql(u8, status, "ok") and !std.mem.eql(u8, status, "error")) return error.InvalidSpan;
    const error_type = optionalString(attrs, "error.type");
    const subagent = try optionalInteger(attrs, "reirin.subagent_id");
    return .{
        .t = try integer(i64, object, "t"),
        .ms = try duration(object),
        .span = reportName(try string(object, "name")),
        .trace_id = trace_id,
        .turn = try optionalInteger(attrs, "reirin.turn_id"),
        .step = try optionalInteger(attrs, "reirin.step_id"),
        .subagent = subagent,
        .agent = if (subagent == 0) "main" else optionalString(attrs, "gen_ai.agent.name"),
        .outcome = optionalString(attrs, "reirin.outcome"),
        .status = if (std.mem.eql(u8, status, "error") and error_type.len > 0) error_type else status,
    };
}

fn identifier(comptime N: usize, text: []const u8) ![N]u8 {
    if (text.len != N * 2) return error.InvalidSpan;
    var result: [N]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, text) catch return error.InvalidSpan;
    return result;
}

fn duration(object: std.json.ObjectMap) !u64 {
    const value = object.get("ms") orelse return error.InvalidSpan;
    return switch (value) {
        .integer => |ms| std.math.cast(u64, ms) orelse error.InvalidSpan,
        .float => |ms| blk: {
            // The f64 representation of maxInt(u64) rounds up to 2^64, so the
            // upper bound is exclusive before the trapping float-to-int cast.
            const limit: f64 = @floatFromInt(std.math.maxInt(u64));
            if (!std.math.isFinite(ms) or ms < 0 or ms >= limit) return error.InvalidSpan;
            break :blk @intFromFloat(ms);
        },
        else => error.InvalidSpan,
    };
}

fn optionalInteger(object: std.json.ObjectMap, name: []const u8) !u64 {
    if (!object.contains(name)) return 0;
    return integer(u64, object, name);
}

fn reportName(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "chat ")) return "provider_request";
    if (std.mem.startsWith(u8, name, "execute_tool ")) return "tool";
    if (std.mem.startsWith(u8, name, "invoke_agent ")) return "subagent";
    const names = .{
        .{ "reirin.turn", "turn" },
        .{ "reirin.step", "step" },
        .{ "reirin.tool_prepare", "tool_prepare" },
        .{ "reirin.permission", "permission" },
        .{ "reirin.permission_review", "permission_review" },
        .{ "reirin.compaction", "compaction" },
        .{ "reirin.recovery", "recovery" },
        .{ "reirin.recovery_checkpoint", "recovery_checkpoint" },
        .{ "reirin.code_action", "code_action" },
        .{ "reirin.cot_review", "cot_review" },
        .{ "reirin.intent_plan", "intent_plan" },
        .{ "reirin.computer.request", "computer_request" },
        .{ "reirin.computer.observe", "computer_observe" },
    };
    inline for (names) |mapping| {
        if (std.mem.eql(u8, name, mapping[0])) return mapping[1];
    }
    return name;
}

fn resolveAgents(spans: []Span) void {
    // The invoke_agent span may be written after all of its child spans.
    for (spans) |*span| {
        if (span.agent.len != 0) continue;
        for (spans) |candidate| {
            if (candidate.subagent == span.subagent and
                std.mem.eql(u8, &candidate.trace_id, &span.trace_id) and candidate.agent.len != 0)
            {
                span.agent = candidate.agent;
                break;
            }
        }
    }
    for (spans) |*span| {
        if (span.agent.len == 0) span.agent = "subagent";
    }
}

fn sameTurn(a: Span, b: Span) bool {
    return a.turn == b.turn and a.subagent == b.subagent and std.mem.eql(u8, &a.trace_id, &b.trace_id);
}

fn optionalString(object: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = object.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

fn integer(comptime T: type, object: std.json.ObjectMap, name: []const u8) !T {
    const value = object.get(name) orelse return error.InvalidSpan;
    if (value != .integer) return error.InvalidSpan;
    return std.math.cast(T, value.integer) orelse error.InvalidSpan;
}

fn string(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidSpan;
    if (value != .string) return error.InvalidSpan;
    return value.string;
}

fn totalsByName(arena: Allocator, spans: []const Span) ![]SpanTotal {
    var totals: std.ArrayList(SpanTotal) = .empty;
    var durations: std.ArrayList(u64) = .empty;
    for (spans, 0..) |span, index| {
        const seen = for (spans[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.span, span.span)) break true;
        } else false;
        if (seen) continue;
        durations.clearRetainingCapacity();
        var total: u64 = 0;
        for (spans[index..]) |candidate| {
            if (!std.mem.eql(u8, candidate.span, span.span)) continue;
            try durations.append(arena, candidate.ms);
            total +|= candidate.ms;
        }
        std.mem.sortUnstable(u64, durations.items, {}, std.sort.asc(u64));
        try totals.append(arena, .{
            .name = span.span,
            .count = durations.items.len,
            .total_ms = total,
            .p50_ms = durations.items[(durations.items.len - 1) / 2],
            .max_ms = durations.items[durations.items.len - 1],
        });
    }
    std.mem.sortUnstable(SpanTotal, totals.items, {}, struct {
        fn lessThan(_: void, a: SpanTotal, b: SpanTotal) bool {
            return a.total_ms > b.total_ms;
        }
    }.lessThan);
    return totals.items;
}

fn turnBreakdowns(arena: Allocator, spans: []const Span) ![]TurnBreakdown {
    var turns: std.ArrayList(TurnBreakdown) = .empty;
    for (spans) |span| {
        if (!std.mem.eql(u8, span.span, "turn")) continue;
        var turn = TurnBreakdown{ .turn = span.turn, .agent = span.agent, .wall_ms = span.ms };
        for (spans) |part| {
            if (!sameTurn(part, span)) continue;
            if (std.mem.eql(u8, part.span, "provider_request")) {
                turn.steps += 1;
                if (stepRejected(spans, part)) turn.rejected_ms +|= part.ms else turn.model_ms +|= part.ms;
            } else if (std.mem.eql(u8, part.span, "tool")) {
                turn.tool_ms +|= part.ms;
            } else if (std.mem.eql(u8, part.span, "permission_review") or
                std.mem.eql(u8, part.span, "compaction") or
                std.mem.eql(u8, part.span, "recovery"))
            {
                turn.other_ms +|= part.ms;
            } else if (std.mem.eql(u8, part.span, "code_action") and std.mem.eql(u8, part.outcome, "rejected")) {
                turn.rejected_actions += 1;
            }
        }
        turn.idle_ms = turn.wall_ms -| (turn.model_ms +| turn.rejected_ms +| turn.tool_ms +| turn.other_ms);
        try turns.append(arena, turn);
    }
    return turns.items;
}

/// A model request whose step ended in a rejected code action produced
/// nothing usable; its time is attributed to rejected actions.
fn stepRejected(spans: []const Span, request: Span) bool {
    if (request.step == 0) return false;
    for (spans) |span| {
        if (sameTurn(span, request) and span.step == request.step and
            std.mem.eql(u8, span.span, "code_action") and
            std.mem.eql(u8, span.outcome, "rejected")) return true;
    }
    return false;
}

fn slowestSpans(arena: Allocator, spans: []const Span) ![]SlowSpan {
    var slow: std.ArrayList(SlowSpan) = .empty;
    for (spans) |span| {
        if (std.mem.eql(u8, span.span, "turn")) continue;
        const status = if (std.mem.eql(u8, span.status, "ok")) "" else span.status;
        try slow.append(arena, .{ .span = span.span, .agent = span.agent, .turn = span.turn, .step = span.step, .t = span.t, .ms = span.ms, .status = status });
    }
    std.mem.sortUnstable(SlowSpan, slow.items, {}, struct {
        fn lessThan(_: void, a: SlowSpan, b: SlowSpan) bool {
            return a.ms > b.ms;
        }
    }.lessThan);
    return slow.items[0..@min(slow.items.len, slowest_limit)];
}

test "timing report attributes telemetry spans and ignores logs while skipping a truncated tail" {
    const log =
        \\{"type":"span","t":0,"ms":10000.0,"name":"reirin.turn","trace_id":"11111111111111111111111111111111","span_id":"0000000000000001","parent_span_id":null,"status":"ok","attrs":{"reirin.turn_id":1,"reirin.turn.kind":"root","reirin.outcome":"completed"},"events":[]}
        \\{"type":"span","t":0,"ms":3000.0,"name":"chat model-a","trace_id":"11111111111111111111111111111111","span_id":"0000000000000002","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":1,"gen_ai.request.model":"model-a","reirin.ttft_ms":1500},"events":[]}
        \\{"type":"span","t":3000,"ms":0.0,"name":"reirin.code_action","trace_id":"11111111111111111111111111111111","span_id":"0000000000000003","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":1,"reirin.outcome":"rejected"},"events":[]}
        \\{"type":"span","t":3000,"ms":2000,"name":"chat model-b","trace_id":"11111111111111111111111111111111","span_id":"0000000000000004","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2,"gen_ai.request.model":"model-b"},"events":[]}
        \\{"type":"span","t":5000,"ms":1000.0,"name":"execute_tool shell","trace_id":"11111111111111111111111111111111","span_id":"0000000000000005","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2,"gen_ai.tool.name":"shell"},"events":[]}
        \\{"type":"span","t":6000,"ms":500,"name":"execute_tool read_file","trace_id":"11111111111111111111111111111111","span_id":"0000000000000006","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2,"gen_ai.tool.name":"read_file"},"events":[]}
        \\{"type":"span","t":6500,"ms":400.0,"name":"reirin.permission_review","trace_id":"11111111111111111111111111111111","span_id":"0000000000000007","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2,"reirin.review.decision":"clear"},"events":[]}
        \\{"type":"span","t":6900,"ms":200.0,"name":"reirin.compaction","trace_id":"11111111111111111111111111111111","span_id":"0000000000000008","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2},"events":[]}
        \\{"type":"span","t":7100,"ms":100.0,"name":"reirin.recovery","trace_id":"11111111111111111111111111111111","span_id":"0000000000000009","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2},"events":[]}
        \\{"type":"span","t":7200,"ms":700,"name":"reirin.future_span","trace_id":"11111111111111111111111111111111","span_id":"000000000000000a","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":1,"reirin.step_id":2},"events":[]}
        \\{"type":"span","t":0,"ms":4000.0,"name":"chat model-a","trace_id":"11111111111111111111111111111111","span_id":"000000000000000b","parent_span_id":"000000000000000c","status":"error","attrs":{"reirin.turn_id":9,"reirin.step_id":1,"reirin.subagent_id":42,"error.type":"StreamStalled"},"events":[]}
        \\{"type":"span","t":0,"ms":4500.0,"name":"invoke_agent pty-tests","trace_id":"11111111111111111111111111111111","span_id":"000000000000000c","parent_span_id":"0000000000000001","status":"ok","attrs":{"reirin.turn_id":9,"reirin.subagent_id":42,"gen_ai.agent.name":"pty-tests"},"events":[]}
        \\{"type":"span","t":0,"ms":4500.0,"name":"reirin.turn","trace_id":"11111111111111111111111111111111","span_id":"000000000000000d","parent_span_id":"000000000000000c","status":"ok","attrs":{"reirin.turn_id":9,"reirin.subagent_id":42,"reirin.turn.kind":"subagent"},"events":[]}
        \\{"type":"log","t":7900,"level":"info","scope":"agent","event":"completed","body":"turn completed","trace_id":"11111111111111111111111111111111","span_id":"0000000000000001","attrs":{"reirin.turn_id":1}}
        \\{"type":"span","t":7900,"ms":90.0,"name":"execute_tool shell","attrs":{
    ;
    var report = try collect(std.testing.allocator, log);
    defer report.deinit();
    try std.testing.expectEqual(@as(u64, 13), report.spans_read);
    try std.testing.expectEqual(@as(u64, 1), report.skipped_lines);
    try std.testing.expectEqual(@as(u64, 10000), report.turn_wall_ms);

    try std.testing.expectEqual(@as(usize, 2), report.turns.len);
    const turn = report.turns[0];
    try std.testing.expectEqualStrings("main", turn.agent);
    try std.testing.expectEqual(@as(u64, 2000), turn.model_ms);
    try std.testing.expectEqual(@as(u64, 3000), turn.rejected_ms);
    try std.testing.expectEqual(@as(u64, 1500), turn.tool_ms);
    try std.testing.expectEqual(@as(u64, 700), turn.other_ms);
    try std.testing.expectEqual(@as(u64, 2800), turn.idle_ms);
    try std.testing.expectEqual(@as(u64, 2), turn.steps);
    try std.testing.expectEqual(@as(u64, 1), turn.rejected_actions);
    try std.testing.expectEqualStrings("pty-tests", report.turns[1].agent);
    try std.testing.expectEqual(@as(u64, 4000), report.turns[1].model_ms);
    try std.testing.expectEqual(@as(u64, 0), report.turns[1].rejected_ms);

    try std.testing.expectEqualStrings("turn", report.spans[0].name);
    const requests = for (report.spans) |total| {
        if (std.mem.eql(u8, total.name, "provider_request")) break total;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 3), requests.count);
    try std.testing.expectEqual(@as(u64, 9000), requests.total_ms);
    try std.testing.expectEqual(@as(u64, 3000), requests.p50_ms);
    try std.testing.expectEqual(@as(u64, 4000), requests.max_ms);
    const tools = for (report.spans) |total| {
        if (std.mem.eql(u8, total.name, "tool")) break total;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 2), tools.count);
    try std.testing.expectEqual(@as(u64, 1500), tools.total_ms);
    try std.testing.expectEqual(@as(u64, 500), tools.p50_ms);
    try std.testing.expectEqual(@as(u64, 1000), tools.max_ms);
    const unknown = for (report.spans) |total| {
        if (std.mem.eql(u8, total.name, "reirin.future_span")) break total;
    } else return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u64, 700), unknown.total_ms);

    try std.testing.expectEqual(@as(usize, slowest_limit), report.slowest.len);
    try std.testing.expectEqualStrings("pty-tests", report.slowest[0].agent);
    try std.testing.expectEqual(@as(u64, 4500), report.slowest[0].ms);
    try std.testing.expectEqualStrings("StreamStalled", report.slowest[1].status);
    for (report.slowest) |span| try std.testing.expect(!std.mem.eql(u8, span.span, "turn"));
}

test "timing report reads core local encoder records with optional product ids and fractional milliseconds" {
    const sink = @import("../telemetry/sink_local.zig");
    const alloc = std.testing.allocator;
    const span = try sink.encodeLocalSpan(alloc, .{
        .name = "chat fixture-model",
        .trace_id = @splat(0xab),
        .span_id = @splat(0xcd),
        .start_time_unix_nano = 123 * std.time.ns_per_ms,
        .end_time_unix_nano = 123 * std.time.ns_per_ms + 2_750_000,
        .status = .@"error",
        .attributes = &.{.{ .key = "error.type", .value = .{ .string = "FixtureFailure" } }},
    });
    defer alloc.free(span);
    const log = try sink.encodeLocalLog(alloc, .{
        .time_unix_nano = 126 * std.time.ns_per_ms,
        .level = .info,
        .scope = "fixture",
        .body = "metadata only",
    });
    defer alloc.free(log);
    const bytes = try std.mem.concat(alloc, u8, &.{ span, "\n", log, "\n" });
    defer alloc.free(bytes);

    var report = try collect(alloc, bytes);
    defer report.deinit();
    try std.testing.expectEqual(@as(u64, 1), report.spans_read);
    try std.testing.expectEqual(@as(u64, 0), report.skipped_lines);
    try std.testing.expectEqual(@as(usize, 0), report.turns.len);
    try std.testing.expectEqual(@as(u64, 0), report.turn_wall_ms);
    try std.testing.expectEqualStrings("provider_request", report.spans[0].name);
    try std.testing.expectEqual(@as(u64, 2), report.spans[0].total_ms);
    try std.testing.expectEqual(@as(u64, 2), report.spans[0].p50_ms);
    try std.testing.expectEqualStrings("main", report.slowest[0].agent);
    try std.testing.expectEqual(@as(u64, 0), report.slowest[0].turn);
    try std.testing.expectEqual(@as(u64, 0), report.slowest[0].step);
    try std.testing.expectEqual(@as(i64, 123), report.slowest[0].t);
    try std.testing.expectEqualStrings("FixtureFailure", report.slowest[0].status);
}

test "timing report safely accepts integer and finite nonnegative float durations" {
    const cases = [_]struct { json: []const u8, ms: ?u64 }{
        .{ .json = "0", .ms = 0 },
        .{ .json = "1", .ms = 1 },
        .{ .json = "1.75", .ms = 1 },
        .{ .json = "0.125", .ms = 0 },
        .{ .json = "9e0", .ms = 9 },
        .{ .json = "9223372036854775807", .ms = 9223372036854775807 },
        .{ .json = "-1", .ms = null },
        .{ .json = "-0.125", .ms = null },
        .{ .json = "18446744073709551616.0", .ms = null },
        .{ .json = "1e100", .ms = null },
        .{ .json = "1e309", .ms = null },
        .{ .json = "\"12\"", .ms = null },
        .{ .json = "null", .ms = null },
    };
    for (cases) |case| {
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{
            "{\"type\":\"span\",\"t\":0,\"ms\":",
            case.json,
            ",\"name\":\"reirin.future_span\",\"trace_id\":\"11111111111111111111111111111111\",\"span_id\":\"0000000000000001\",\"parent_span_id\":null,\"status\":\"ok\",\"attrs\":{},\"events\":[]}",
        });
        defer std.testing.allocator.free(bytes);
        var report = try collect(std.testing.allocator, bytes);
        defer report.deinit();
        if (case.ms) |ms| {
            try std.testing.expectEqual(@as(u64, 1), report.spans_read);
            try std.testing.expectEqual(@as(u64, 0), report.skipped_lines);
            try std.testing.expectEqual(ms, report.spans[0].total_ms);
        } else {
            try std.testing.expectEqual(@as(u64, 0), report.spans_read);
            try std.testing.expectEqual(@as(u64, 1), report.skipped_lines);
        }
    }
}

test "timing report skips untyped unknown and malformed records rather than treating them as logs" {
    const log =
        \\{"t":0,"ms":10,"name":"reirin.turn","attrs":{}}
        \\[]
        \\{"type":"future_record"}
        \\{"type":"span","t":0,"name":"reirin.turn","attrs":{}}
        \\{"type":"span","t":0,"ms":1,"name":"reirin.turn","attrs":[]}
        \\{"type":"log","t":0,"level":"info","scope":"fixture","event":null,"body":"ignored","trace_id":"00000000000000000000000000000000","span_id":"0000000000000000","attrs":{}}
        \\{"type":"log","body":
    ;
    var report = try collect(std.testing.allocator, log);
    defer report.deinit();
    try std.testing.expectEqual(@as(u64, 0), report.spans_read);
    try std.testing.expectEqual(@as(u64, 6), report.skipped_lines);
}

test "timing report isolates repeated product ids by trace and subagent rather than display name" {
    const sink = @import("../telemetry/sink_local.zig");
    const cases = [_]struct {
        trace: u8 = 1,
        subagent: i64 = 0,
        name: []const u8,
        ms: u64,
        agent: []const u8 = "",
        rejected: bool = false,
    }{
        .{ .name = "reirin.turn", .ms = 1000 },
        .{ .name = "chat root-a", .ms = 100 },
        .{ .trace = 2, .name = "reirin.turn", .ms = 2000 },
        .{ .trace = 2, .name = "chat root-b", .ms = 200 },
        .{ .trace = 2, .name = "reirin.code_action", .ms = 0, .rejected = true },
        .{ .subagent = 7, .name = "reirin.turn", .ms = 1000, .agent = "main" },
        .{ .subagent = 7, .name = "chat child-a", .ms = 300 },
        .{ .subagent = 8, .name = "reirin.turn", .ms = 1000 },
        .{ .subagent = 8, .name = "chat child-b", .ms = 400 },
        .{ .subagent = 8, .name = "reirin.code_action", .ms = 0, .rejected = true },
        .{ .subagent = 9, .name = "reirin.turn", .ms = 1000 },
        .{ .subagent = 9, .name = "chat child-c", .ms = 500 },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for (cases, 0..) |case, index| {
        const bytes = try sink.encodeLocalSpan(std.testing.allocator, .{
            .name = case.name,
            .trace_id = @splat(case.trace),
            .span_id = @splat(@intCast(index + 1)),
            .start_time_unix_nano = 0,
            .end_time_unix_nano = case.ms * std.time.ns_per_ms,
            .attributes = &.{
                .{ .key = "reirin.turn_id", .value = .{ .int = 1 } },
                .{ .key = "reirin.step_id", .value = .{ .int = 1 } },
                .{ .key = "reirin.subagent_id", .value = .{ .int = case.subagent } },
                .{ .key = "gen_ai.agent.name", .value = .{ .string = case.agent } },
                .{ .key = "reirin.outcome", .value = .{ .string = if (case.rejected) "rejected" else "completed" } },
            },
        });
        defer std.testing.allocator.free(bytes);
        try out.writer.writeAll(bytes);
        try out.writer.writeByte('\n');
    }
    var report = try collect(std.testing.allocator, out.written());
    defer report.deinit();
    try std.testing.expectEqual(@as(u64, cases.len), report.spans_read);
    try std.testing.expectEqual(@as(u64, 0), report.skipped_lines);
    try std.testing.expectEqual(@as(u64, 3000), report.turn_wall_ms);
    try std.testing.expectEqual(@as(usize, 5), report.turns.len);
    const model_ms = [_]u64{ 100, 0, 300, 0, 500 };
    const rejected_ms = [_]u64{ 0, 200, 0, 400, 0 };
    for (report.turns, model_ms, rejected_ms) |turn, model, rejected| {
        try std.testing.expectEqual(model, turn.model_ms);
        try std.testing.expectEqual(rejected, turn.rejected_ms);
        try std.testing.expectEqual(@as(u64, 1), turn.steps);
    }
    try std.testing.expectEqualStrings("main", report.turns[2].agent);
    try std.testing.expectEqualStrings("subagent", report.turns[3].agent);
    try std.testing.expectEqualStrings("subagent", report.turns[4].agent);
}
