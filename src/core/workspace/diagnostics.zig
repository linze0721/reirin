//! Bounded, read-only views of the current local telemetry.jsonl file.
//!
//! Each API takes an independent file snapshot. Totals cover at most the newest
//! 32 MiB of the current file, not rotated files or earlier sessions. Malformed,
//! incomplete, oversized, or allocation-budget-exceeding lines are skipped. No
//! diagnostic state survives a call, and reading never emits telemetry itself.

const std = @import("std");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const tool_result_display = @import("../tooling/tool_result_display.zig");

pub const network_ring_capacity: usize = 32;
pub const network_turn_rollup_capacity: usize = 16;
pub const tool_call_ring_capacity: usize = 64;
pub const compaction_ring_capacity: usize = 64;
pub const render_ring_capacity: usize = 256;
pub const model_catalog_ring_capacity: usize = 32;
pub const problem_capacity: usize = 64;

const max_file_bytes: u64 = 32 * 1024 * 1024;
const max_line_bytes: usize = 1024 * 1024;
const max_parse_bytes: usize = 8 * 1024 * 1024;
const max_model_len = 64;
const max_error_len = 48;
const max_stop_reason_len = 48;
const max_gateway_schema_diagnostic_len = 160;
const max_gateway_request_shape_len = 512;
const max_name_len = 64;
const max_args_len = 1200;
const max_result_len = 2000;

const NetworkCallKind = enum { gateway, web_search, web_fetch_target };

pub const NetworkCall = struct {
    kind: NetworkCallKind = .gateway,
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    status: u16 = 0,
    response_bytes: u32 = 0,
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    is_web_search: bool = false,
    web_search_requests: u32 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    model_buf: [max_model_len]u8 = @splat(0),
    model_len: u8 = 0,
    error_buf: [max_error_len]u8 = @splat(0),
    error_len: u8 = 0,
    stop_reason_buf: [max_stop_reason_len]u8 = @splat(0),
    stop_reason_len: u8 = 0,
    gateway_schema_diagnostic_buf: [max_gateway_schema_diagnostic_len]u8 = @splat(0),
    gateway_schema_diagnostic_len: u16 = 0,
    gateway_request_shape_buf: [max_gateway_request_shape_len]u8 = @splat(0),
    gateway_request_shape_len: u16 = 0,

    pub fn model(self: *const NetworkCall) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn errorName(self: *const NetworkCall) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn terminalStopReason(self: *const NetworkCall) []const u8 {
        return self.stop_reason_buf[0..self.stop_reason_len];
    }

    pub fn gatewaySchemaDiagnostic(self: *const NetworkCall) []const u8 {
        return self.gateway_schema_diagnostic_buf[0..self.gateway_schema_diagnostic_len];
    }

    pub fn gatewayRequestShape(self: *const NetworkCall) []const u8 {
        return self.gateway_request_shape_buf[0..self.gateway_request_shape_len];
    }

    fn setModel(self: *NetworkCall, name: []const u8) void {
        self.model_len = copyText(&self.model_buf, name);
    }

    fn setError(self: *NetworkCall, name: []const u8) void {
        self.error_len = copyText(&self.error_buf, name);
    }

    fn setTerminalStopReason(self: *NetworkCall, reason: []const u8) void {
        self.stop_reason_len = copyText(&self.stop_reason_buf, reason);
    }

    fn setGatewaySchemaDiagnostic(self: *NetworkCall, diagnostic: []const u8) void {
        self.gateway_schema_diagnostic_len = copyText(&self.gateway_schema_diagnostic_buf, diagnostic);
    }

    fn setGatewayRequestShape(self: *NetworkCall, shape: []const u8) void {
        self.gateway_request_shape_len = copyText(&self.gateway_request_shape_buf, shape);
    }

    pub fn isError(self: *const NetworkCall) bool {
        return self.error_len > 0 or (self.status != 0 and self.status >= 400);
    }
};

/// Historical API name; these totals cover the bounded current-file scan.
const NetworkLifetimeStats = struct {
    total_calls: u64 = 0,
    ok_calls: u64 = 0,
    error_calls: u64 = 0,
    total_duration_ms: u64 = 0,
    evicted_turns: u64 = 0,
};

pub const NetworkTurnRollup = struct {
    turn_id: u64 = 0,
    calls: u32 = 0,
    error_calls: u32 = 0,
    subagent_calls: u32 = 0,
    total_duration_ms: u64 = 0,
    first_started_at_ms: i64 = 0,
};

pub const ToolCallOutcome = enum(u8) {
    succeeded,
    rejected,
    command_failed,
    tool_failed,
    runtime_failed,
};

pub const ToolCallMetric = struct {
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    outcome: ToolCallOutcome = .succeeded,
    subagent_id: u64 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    args_buf: [max_args_len]u8 = @splat(0),
    args_len: u16 = 0,
    args_total_bytes: u32 = 0,
    result_buf: [max_result_len]u8 = @splat(0),
    result_len: u16 = 0,
    result_total_bytes: u32 = 0,

    pub fn name(self: *const ToolCallMetric) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn args(self: *const ToolCallMetric) []const u8 {
        return self.args_buf[0..self.args_len];
    }

    pub fn result(self: *const ToolCallMetric) []const u8 {
        return self.result_buf[0..self.result_len];
    }

    fn setName(self: *ToolCallMetric, value: []const u8) void {
        self.name_len = copyText(&self.name_buf, value);
    }

    fn setArgs(self: *ToolCallMetric, value: []const u8) void {
        self.args_total_bytes = @intCast(@min(value.len, std.math.maxInt(u32)));
        self.args_len = copyText(&self.args_buf, value);
    }

    fn setResult(self: *ToolCallMetric, value: []const u8) void {
        const normalized = tool_result_display.contentForDisplay(value);
        self.result_total_bytes = @intCast(@min(normalized.len, std.math.maxInt(u32)));
        self.result_len = copyText(&self.result_buf, normalized);
    }
};

/// Content fields are populated only from consent-controlled content attributes.
/// Historical API name; these totals cover the bounded current-file scan.
const ToolCallLifetimeStats = struct {
    total_calls: u64 = 0,
    outcome_counts: [@typeInfo(ToolCallOutcome).@"enum".fields.len]u64 = @splat(0),
    total_duration_ms: u64 = 0,

    pub fn countFor(self: *const ToolCallLifetimeStats, outcome: ToolCallOutcome) u64 {
        return self.outcome_counts[@intFromEnum(outcome)];
    }
};

const CompactionKind = enum {
    log,
    failed,
    policy_selected,
    provider_start,
    summary_skipped,
    user_capacity_retry,
    provider_completed,
    summary_cancelled,
    summary_transport_failed,
    summary_incomplete,
    summary_tool_call_rejected,
    summary_truncated,
    summary_invalid_utf8,
    empty_summary_retry,
    summary_empty_exhausted,
    source_checkpointed,
    transaction_failed,
    skipped_no_op,
    capacity_exceeded_at_plan,
    credential_unauthorized,
    candidate_over_capacity,
    committed,
    decision,
    overflow_without_compaction,
    no_compactable_context,
    retention_exhausted,
    retention_forced_zero,
    installed,
    overflow_recovery_incomplete,
    provider_overflow_recovery,
    snapcompact_rendered,
    snapcompact_fallback,
};

pub const CompactionEvent = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    failed: bool = false,
    kind: CompactionKind = .log,
    detail_len: u16 = 0,
    truncated: bool = false,
    detail_buf: [512]u8 = @splat(0),

    pub fn name(self: *const CompactionEvent) []const u8 {
        return @tagName(self.kind);
    }

    pub fn detail(self: *const CompactionEvent) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

const RenderKind = enum {
    source_rewrite,
    source_invalidated,
    history_projection,
    transition,
    commit,
    reset,
    redraw,
    resize,
};

pub const RenderEvent = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    kind: RenderKind = .source_rewrite,
    detail_len: u16 = 0,
    truncated: bool = false,
    detail_buf: [512]u8 = @splat(0),

    pub fn detail(self: *const RenderEvent) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

const ModelCatalogKind = enum { load, lookup, image_gate };

pub const ModelCatalogEvent = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    failed: bool = false,
    kind: ModelCatalogKind = .load,
    detail_len: u16 = 0,
    truncated: bool = false,
    detail_buf: [256]u8 = @splat(0),

    pub fn name(self: *const ModelCatalogEvent) []const u8 {
        return @tagName(self.kind);
    }

    pub fn detail(self: *const ModelCatalogEvent) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

pub const Problem = struct {
    t: i64 = 0,
    level: telemetry.Level = .warn,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    scope_buf: [64]u8 = @splat(0),
    scope_len: u8 = 0,
    body_buf: [512]u8 = @splat(0),
    body_len: u16 = 0,

    pub fn scope(self: *const Problem) []const u8 {
        return self.scope_buf[0..self.scope_len];
    }

    pub fn body(self: *const Problem) []const u8 {
        return self.body_buf[0..self.body_len];
    }
};

const ShutdownStage = struct {
    name_buf: [96]u8 = @splat(0),
    name_len: u8 = 0,
    step_ms: u64 = 0,
    total_ms: u64 = 0,

    pub fn name(self: *const ShutdownStage) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const ShutdownReport = struct {
    /// Root span end time, clamped to the representable timestamp range.
    recorded_at_ms: i64 = 0,
    total_ms: u64 = 0,
    stages: [16]ShutdownStage = undefined,
    stages_len: usize = 0,
};

pub fn snapshotNetworkCalls(ctx: telemetry.Context, out: []NetworkCall) usize {
    return snapshotCurrent(NetworkCall, ctx, out, network_ring_capacity);
}

pub fn networkLifetimeStats(ctx: telemetry.Context) NetworkLifetimeStats {
    var totals: NetworkTotals = .{};
    scanCurrent(ctx, &totals);
    return totals.stats;
}

pub fn snapshotNetworkTurnRollups(ctx: telemetry.Context, out: []NetworkTurnRollup) usize {
    if (out.len == 0) return 0;
    var totals: NetworkTotals = .{};
    scanCurrent(ctx, &totals);
    std.mem.sort(NetworkTurnRollup, totals.turns[0..totals.len], {}, struct {
        fn lessThan(_: void, a: NetworkTurnRollup, b: NetworkTurnRollup) bool {
            return a.turn_id < b.turn_id;
        }
    }.lessThan);
    const n = @min(out.len, totals.len);
    @memcpy(out[0..n], totals.turns[totals.len - n .. totals.len]);
    return n;
}

pub fn snapshotToolCalls(ctx: telemetry.Context, out: []ToolCallMetric) usize {
    return snapshotCurrent(ToolCallMetric, ctx, out, tool_call_ring_capacity);
}

pub fn toolCallLifetimeStats(ctx: telemetry.Context) ToolCallLifetimeStats {
    var totals: ToolTotals = .{};
    scanCurrent(ctx, &totals);
    return totals.stats;
}

pub fn snapshotCompactionEvents(ctx: telemetry.Context, out: []CompactionEvent) usize {
    return snapshotCurrent(CompactionEvent, ctx, out, compaction_ring_capacity);
}

pub fn snapshotRenderEvents(ctx: telemetry.Context, out: []RenderEvent) usize {
    return snapshotCurrent(RenderEvent, ctx, out, render_ring_capacity);
}

pub fn snapshotModelCatalogEvents(ctx: telemetry.Context, out: []ModelCatalogEvent) usize {
    return snapshotCurrent(ModelCatalogEvent, ctx, out, model_catalog_ring_capacity);
}

pub fn snapshotProblems(ctx: telemetry.Context, out: []Problem) usize {
    return snapshotCurrent(Problem, ctx, out, problem_capacity);
}

/// Reads only `path`, never a sidecar or rotated backup. Stages may precede the
/// completed root in JSONL (the core writes spans when they end).
pub fn lastShutdown(path: []const u8) ?ShutdownReport {
    telemetry.flush();
    return lastShutdownNoFlush(path);
}

fn lastShutdownNoFlush(path: []const u8) ?ShutdownReport {
    var shutdown: ShutdownReader = .{};
    scanPath(path, &shutdown);
    return shutdown.report;
}

/// Finds the latest shutdown from the explicit destination, profile log and
/// saved session telemetry files. Reading never starts telemetry or creates files.
pub fn latestShutdown(alloc: std.mem.Allocator) ?ShutdownReport {
    telemetry.flush();
    var latest: ?ShutdownReport = null;
    var path_buf: [telemetry.max_path_bytes]u8 = undefined;
    if (telemetry.currentPath(.{}, &path_buf)) |path| newestShutdown(&latest, path);
    const home = io_mod.getenv("HOME") orelse return latest;
    const profile_path = std.fmt.allocPrint(alloc, "{s}/.reirin/logs/telemetry.jsonl", .{home}) catch return latest;
    defer alloc.free(profile_path);
    newestShutdown(&latest, profile_path);
    const sessions_path = std.fmt.allocPrint(alloc, "{s}/.reirin/sessions", .{home}) catch return latest;
    defer alloc.free(sessions_path);
    var sessions = std.Io.Dir.openDirAbsolute(io_mod.getIo(), sessions_path, .{ .iterate = true }) catch return latest;
    defer sessions.close(io_mod.getIo());
    var it = sessions.iterate();
    while (it.next(io_mod.getIo()) catch return latest) |entry| {
        if (entry.kind != .directory) continue;
        const path = std.fmt.allocPrint(alloc, "{s}/{s}/logs/telemetry.jsonl", .{ sessions_path, entry.name }) catch continue;
        defer alloc.free(path);
        newestShutdown(&latest, path);
    }
    return latest;
}

fn newestShutdown(latest: *?ShutdownReport, path: []const u8) void {
    const report = lastShutdownNoFlush(path) orelse return;
    if (latest.* == null or report.recorded_at_ms > latest.*.?.recorded_at_ms) latest.* = report;
}

fn copyText(dest: anytype, source: []const u8) if (@sizeOf(@TypeOf(dest.*)) <= 255) u8 else u16 {
    const n = @min(dest.len, source.len);
    @memcpy(dest[0..n], source[0..n]);
    return @intCast(n);
}

// Caller-owned bounded scratch windows; unlike the removed rings, they have no
// global storage, locks, producer API, or lifetime beyond a single file scan.
fn Window(comptime T: type) type {
    return struct {
        out: []T,
        len: usize = 0,
        next: usize = 0,

        fn append(self: *@This(), value: T) void {
            if (self.out.len == 0) return;
            self.out[self.next] = value;
            self.next = (self.next + 1) % self.out.len;
            self.len = @min(self.len + 1, self.out.len);
        }

        fn finish(self: *@This()) usize {
            if (self.len == self.out.len and self.len > 0) {
                std.mem.rotate(T, self.out, self.next);
            }
            return self.len;
        }
    };
}

fn Snapshot(comptime T: type) type {
    return struct {
        window: Window(T),
        sequence: u64 = 0,

        fn accept(self: *@This(), record: std.json.Value) void {
            var value = decode(T, record) orelse return;
            if (@hasField(T, "sequence")) {
                self.sequence +|= 1;
                value.sequence = self.sequence;
            }
            self.window.append(value);
        }
    };
}

fn snapshotCurrent(comptime T: type, ctx: telemetry.Context, out: []T, capacity: usize) usize {
    if (out.len == 0) return 0;
    var snapshot: Snapshot(T) = .{ .window = .{ .out = out[0..@min(out.len, capacity)] } };
    scanCurrent(ctx, &snapshot);
    return snapshot.window.finish();
}

fn scanCurrent(ctx: telemetry.Context, state: anytype) void {
    telemetry.flush();
    var path_buf: [telemetry.max_path_bytes]u8 = undefined;
    const path = telemetry.currentPath(ctx, &path_buf) orelse return;
    scanPath(path, state);
}

fn scanPath(path: []const u8, state: anytype) void {
    const io = io_mod.getIo();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    const stat = file.stat(io) catch return;
    if (stat.kind != .file or stat.size == 0) return;

    // One fixed allocation bounds both the line and every JSON parser allocation.
    // A line containing pathological JSON cannot grow an arena without limit.
    const scratch = std.heap.page_allocator.alloc(u8, max_line_bytes + max_parse_bytes) catch return;
    defer std.heap.page_allocator.free(scratch);
    const line = scratch[0..max_line_bytes];
    var parser: std.heap.FixedBufferAllocator = .init(scratch[max_line_bytes..]);
    var chunk: [16 * 1024]u8 = undefined;
    var position: u64 = stat.size -| max_file_bytes;
    var dropping = position != 0;
    var used: usize = 0;
    while (position < stat.size) {
        const wanted: usize = @intCast(@min(chunk.len, stat.size - position));
        const n = file.readPositionalAll(io, chunk[0..wanted], position) catch return;
        if (n == 0) break;
        position += n;
        var start: usize = 0;
        if (dropping) {
            // A truncated or oversized line contributes no records. Skip its
            // whole chunk rather than branching once for every discarded byte.
            const newline = std.mem.findScalar(u8, chunk[0..n], '\n') orelse continue;
            start = newline + 1;
            used = 0;
            dropping = false;
        }
        for (chunk[start..n]) |byte| {
            if (byte == '\n') {
                if (!dropping and used != 0) parseLine(line[0..used], &parser, state);
                used = 0;
                dropping = false;
            } else if (!dropping) {
                if (used == line.len) {
                    used = 0;
                    dropping = true;
                } else {
                    line[used] = byte;
                    used += 1;
                }
            }
        }
    }
    if (!dropping and used != 0) parseLine(line[0..used], &parser, state);
}

fn parseLine(line: []const u8, parser: *std.heap.FixedBufferAllocator, state: anytype) void {
    parser.reset();
    const value = std.json.parseFromSliceLeaky(std.json.Value, parser.allocator(), line, .{
        .max_value_len = max_line_bytes,
        .allocate = .alloc_if_needed,
        .duplicate_field_behavior = .use_last,
    }) catch return;
    if (value == .object) state.accept(value);
}

fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn text(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

fn equals(value: ?std.json.Value, expected: []const u8) bool {
    return std.mem.eql(u8, text(value), expected);
}

fn integer(comptime T: type, value: ?std.json.Value) T {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| std.math.cast(T, n) orelse if (n < 0) 0 else std.math.maxInt(T),
        .number_string => |n| std.fmt.parseInt(T, n, 10) catch 0,
        .float => |n| blk: {
            if (!std.math.isFinite(n) or n <= 0) break :blk 0;
            // The f64 representation of maxInt(u64) rounds to 2^64; compare
            // before conversion so that value and larger numbers cannot trap.
            if (n >= @as(f64, @floatFromInt(std.math.maxInt(T)))) break :blk std.math.maxInt(T);
            break :blk @intFromFloat(n);
        },
        else => 0,
    };
}

fn timestamp(record: std.json.Value) i64 {
    return integer(i64, field(record, "t"));
}

fn attrs(record: std.json.Value) std.json.Value {
    return field(record, "attrs") orelse .null;
}

fn level(record: std.json.Value) ?telemetry.Level {
    const name = text(field(record, "level"));
    if (std.mem.eql(u8, name, "error")) return .err;
    return std.meta.stringToEnum(telemetry.Level, name);
}

fn isProblem(record: std.json.Value) bool {
    const severity = level(record) orelse return false;
    return severity == .warn or severity == .err or severity == .fatal;
}

fn eventName(record: std.json.Value) []const u8 {
    const name = text(field(record, "event"));
    return if (name.len != 0) name else text(field(attrs(record), "event.name"));
}

fn decode(comptime T: type, record: std.json.Value) ?T {
    if (T == NetworkCall) return networkCall(record);
    if (T == ToolCallMetric) return toolCall(record);
    if (!equals(field(record, "type"), "log")) return null;
    const a = attrs(record);
    const body = text(field(record, "body"));
    if (T == Problem) {
        if (!isProblem(record)) return null;
        var result: Problem = .{
            .t = timestamp(record),
            .level = level(record).?,
            .turn_id = integer(u64, field(a, "reirin.turn_id")),
            .step_id = integer(u64, field(a, "reirin.step_id")),
            .subagent_id = integer(u64, field(a, "reirin.subagent_id")),
        };
        result.scope_len = copyText(&result.scope_buf, text(field(record, "scope")));
        result.body_len = copyText(&result.body_buf, body);
        return result;
    }
    var result: T = .{ .timestamp_ms = timestamp(record) };
    if (T == CompactionEvent) {
        if (!equals(field(record, "scope"), "context_compaction")) return null;
        const name = eventName(record);
        result.kind = if (name.len == 0) .log else std.meta.stringToEnum(CompactionKind, name) orelse return null;
        result.failed = isProblem(record);
        result.turn_id = integer(u64, field(a, "reirin.turn_id"));
        result.step_id = integer(u64, field(a, "reirin.step_id"));
        result.subagent_id = integer(u64, field(a, "reirin.subagent_id"));
    } else if (T == RenderEvent) {
        if (!equals(field(record, "scope"), "render")) return null;
        result.kind = std.meta.stringToEnum(RenderKind, eventName(record)) orelse return null;
    } else if (T == ModelCatalogEvent) {
        if (!equals(field(record, "scope"), "model_catalog")) return null;
        const name = eventName(record);
        result.kind = if (name.len == 0) .load else std.meta.stringToEnum(ModelCatalogKind, name) orelse return null;
        result.failed = isProblem(record);
    } else @compileError("unsupported diagnostic snapshot type");
    result.detail_len = copyText(&result.detail_buf, body);
    result.truncated = body.len > result.detail_buf.len;
    return result;
}

fn networkCall(record: std.json.Value) ?NetworkCall {
    if (!equals(field(record, "type"), "span")) return null;
    const name = text(field(record, "name"));
    if (!std.mem.startsWith(u8, name, "chat ")) return null;
    const a = attrs(record);
    var call: NetworkCall = .{
        .started_at_ms = timestamp(record),
        .duration_ms = integer(u32, field(record, "ms")),
        .status = integer(u16, field(a, "http.response.status_code")),
        .response_bytes = integer(u32, field(a, "reirin.response_bytes")),
        .input_tokens = integer(u32, field(a, "gen_ai.usage.input_tokens")),
        .output_tokens = integer(u32, field(a, "gen_ai.usage.output_tokens")),
        .web_search_requests = integer(u32, field(a, "reirin.web_search_requests")),
        .turn_id = integer(u64, field(a, "reirin.turn_id")),
        .step_id = integer(u64, field(a, "reirin.step_id")),
        .subagent_id = integer(u64, field(a, "reirin.subagent_id")),
    };
    const search = field(a, "reirin.is_web_search");
    call.is_web_search = (if (search) |value| value == .bool and value.bool else false) or
        call.web_search_requests != 0 or equals(field(a, "gen_ai.operation.name"), "web_search");
    const model = text(field(a, "gen_ai.request.model"));
    call.setModel(if (model.len == 0) name["chat ".len..] else model);
    const error_type = text(field(a, "error.type"));
    call.setError(if (error_type.len == 0 and equals(field(record, "status"), "error")) "error" else error_type);
    const reasons = field(a, "gen_ai.response.finish_reasons");
    if (reasons) |value| {
        call.setTerminalStopReason(if (value == .array and value.array.items.len != 0) text(value.array.items[0]) else text(value));
    }
    call.setGatewaySchemaDiagnostic(text(field(a, "reirin.gateway_schema_diagnostic")));
    call.setGatewayRequestShape(text(field(a, "reirin.gateway_request_shape")));
    return call;
}

fn toolCall(record: std.json.Value) ?ToolCallMetric {
    if (!equals(field(record, "type"), "span")) return null;
    const name = text(field(record, "name"));
    if (!std.mem.startsWith(u8, name, "execute_tool ")) return null;
    const a = attrs(record);
    var call: ToolCallMetric = .{
        .started_at_ms = timestamp(record),
        .duration_ms = integer(u32, field(record, "ms")),
        .subagent_id = integer(u64, field(a, "reirin.subagent_id")),
        .outcome = toolOutcome(record, a),
    };
    const tool_name = text(field(a, "gen_ai.tool.name"));
    call.setName(if (tool_name.len == 0) name["execute_tool ".len..] else tool_name);
    if (field(a, "gen_ai.tool.call.arguments")) |value| {
        if (value == .string) call.setArgs(value.string);
    }
    if (field(a, "gen_ai.tool.call.result")) |value| {
        if (value == .string) call.setResult(value.string);
    }
    call.result_total_bytes = @max(call.result_total_bytes, integer(u32, field(a, "reirin.tool.result_bytes")));
    return call;
}

fn toolOutcome(record: std.json.Value, a: std.json.Value) ToolCallOutcome {
    return std.meta.stringToEnum(ToolCallOutcome, text(field(a, "reirin.tool.outcome"))) orelse
        if (equals(field(record, "status"), "error")) .tool_failed else .succeeded;
}

const NetworkTotals = struct {
    stats: NetworkLifetimeStats = .{},
    turns: [network_turn_rollup_capacity]NetworkTurnRollup = undefined,
    len: usize = 0,

    fn accept(self: *NetworkTotals, record: std.json.Value) void {
        if (!equals(field(record, "type"), "span") or !std.mem.startsWith(u8, text(field(record, "name")), "chat ")) return;
        const a = attrs(record);
        const duration = integer(u32, field(record, "ms"));
        const failed = text(field(a, "error.type")).len != 0 or equals(field(record, "status"), "error") or
            integer(u16, field(a, "http.response.status_code")) >= 400;
        self.stats.total_calls +|= 1;
        if (failed) self.stats.error_calls +|= 1 else self.stats.ok_calls +|= 1;
        self.stats.total_duration_ms +|= duration;
        const turn_id = integer(u64, field(a, "reirin.turn_id"));
        if (turn_id == 0) return;
        const turn = self.turnFor(turn_id);
        turn.calls +|= 1;
        if (failed) turn.error_calls +|= 1;
        if (integer(u64, field(a, "reirin.subagent_id")) != 0) turn.subagent_calls +|= 1;
        turn.total_duration_ms +|= duration;
        const started = timestamp(record);
        if (started > 0 and (turn.first_started_at_ms == 0 or started < turn.first_started_at_ms)) {
            turn.first_started_at_ms = started;
        }
    }

    fn turnFor(self: *NetworkTotals, turn_id: u64) *NetworkTurnRollup {
        var oldest: usize = 0;
        for (self.turns[0..self.len], 0..) |turn, index| {
            if (turn.turn_id == turn_id) return &self.turns[index];
            if (turn.turn_id < self.turns[oldest].turn_id) oldest = index;
        }
        const index = if (self.len < self.turns.len) blk: {
            defer self.len += 1;
            break :blk self.len;
        } else blk: {
            self.stats.evicted_turns +|= 1;
            break :blk oldest;
        };
        self.turns[index] = .{ .turn_id = turn_id };
        return &self.turns[index];
    }
};

const ToolTotals = struct {
    stats: ToolCallLifetimeStats = .{},

    fn accept(self: *ToolTotals, record: std.json.Value) void {
        if (!equals(field(record, "type"), "span") or !std.mem.startsWith(u8, text(field(record, "name")), "execute_tool ")) return;
        const outcome = toolOutcome(record, attrs(record));
        self.stats.total_calls +|= 1;
        self.stats.outcome_counts[@intFromEnum(outcome)] +|= 1;
        self.stats.total_duration_ms +|= integer(u32, field(record, "ms"));
    }
};

const ShutdownReader = struct {
    const PendingStage = struct {
        stage: ShutdownStage,
        t: i64,
        parent_id: [16]u8,
        trace_id: [32]u8,
    };

    report: ?ShutdownReport = null,
    root_t: i64 = 0,
    root_id: [16]u8 = @splat(0),
    root_trace: [32]u8 = @splat(0),
    pending: [16]PendingStage = undefined,
    pending_len: usize = 0,
    pending_next: usize = 0,

    fn accept(self: *ShutdownReader, record: std.json.Value) void {
        if (!equals(field(record, "type"), "span")) return;
        const name = text(field(record, "name"));
        if (std.mem.eql(u8, name, "reirin.shutdown")) {
            const id = spanId(16, field(record, "span_id")) orelse return;
            const trace = spanId(32, field(record, "trace_id")) orelse return;
            // Root shutdown spans have no parent. A nested similarly named span
            // must not replace the process shutdown report.
            const parent = text(field(record, "parent_span_id"));
            if (parent.len != 0 and !std.mem.allEqual(u8, parent, '0')) return;
            self.root_t = timestamp(record);
            self.root_id = id;
            self.root_trace = trace;
            const duration = integer(u64, field(record, "ms"));
            const end = @as(i128, self.root_t) + duration;
            self.report = .{
                .recorded_at_ms = @intCast(std.math.clamp(end, std.math.minInt(i64), std.math.maxInt(i64))),
                .total_ms = duration,
            };
            const start = if (self.pending_len == self.pending.len) self.pending_next else 0;
            for (0..self.pending_len) |index| {
                const stage = &self.pending[(start + index) % self.pending.len];
                if (self.matches(stage)) self.appendStage(stage);
            }
        } else if (std.mem.startsWith(u8, name, "reirin.shutdown.")) {
            const parent = spanId(16, field(record, "parent_span_id")) orelse return;
            const trace = spanId(32, field(record, "trace_id")) orelse return;
            const explicit = text(field(attrs(record), "reirin.shutdown.stage"));
            const stage_name = if (explicit.len == 0) name["reirin.shutdown.".len..] else explicit;
            if (stage_name.len == 0) return;
            var stage: PendingStage = .{
                .stage = .{ .step_ms = integer(u64, field(record, "ms")) },
                .t = timestamp(record),
                .parent_id = parent,
                .trace_id = trace,
            };
            stage.stage.name_len = copyText(&stage.stage.name_buf, stage_name);
            self.pending[self.pending_next] = stage;
            self.pending_next = (self.pending_next + 1) % self.pending.len;
            self.pending_len = @min(self.pending_len + 1, self.pending.len);
            if (self.report != null and self.matches(&stage)) self.appendStage(&stage);
        }
    }

    fn matches(self: *const ShutdownReader, stage: *const PendingStage) bool {
        return std.mem.eql(u8, &self.root_id, &stage.parent_id) and std.mem.eql(u8, &self.root_trace, &stage.trace_id);
    }

    fn appendStage(self: *ShutdownReader, pending: *const PendingStage) void {
        const report = &self.report.?;
        if (report.stages_len == report.stages.len) {
            std.mem.copyForwards(ShutdownStage, report.stages[0 .. report.stages.len - 1], report.stages[1..]);
            report.stages_len -= 1;
        }
        var stage = pending.stage;
        const elapsed = @as(i128, pending.t) + stage.step_ms - self.root_t;
        // Timestamps and durations are quantized independently, so a contained
        // child can appear to end 1 ms beyond its root. The completed root's
        // duration is authoritative for the derived child elapsed interval.
        stage.total_ms = @intCast(std.math.clamp(elapsed, 0, @as(i128, report.total_ms)));
        report.stages[report.stages_len] = stage;
        report.stages_len += 1;
    }
};

fn spanId(comptime size: usize, value: ?std.json.Value) ?[size]u8 {
    const source = text(value);
    if (source.len != size) return null;
    var result: [size]u8 = undefined;
    for (source, &result) |byte, *dest| {
        if (!std.ascii.isHex(byte)) return null;
        dest.* = std.ascii.toLower(byte);
    }
    return result;
}

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(bytes: []const u8) !TestFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "telemetry.jsonl", .data = bytes });
        const path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "telemetry.jsonl");
        const fixture: TestFixture = .{ .tmp = tmp, .path = path };
        telemetry.setLogPath(path);
        return fixture;
    }

    fn replace(self: *TestFixture, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "telemetry.jsonl", .data = bytes });
    }

    fn deinit(self: *TestFixture) void {
        telemetry.setLogPath("");
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

test "diagnostics reader maps standard local chat spans and totals" {
    var fixture = try TestFixture.init(
        \\{"type":"span","t":100,"ms":12.75,"name":"chat fallback","trace_id":"00000000000000000000000000000001","span_id":"0000000000000001","parent_span_id":null,"status":"ok","attrs":{"gen_ai.request.model":"model-a","gen_ai.usage.input_tokens":17,"gen_ai.usage.output_tokens":9,"http.response.status_code":200,"reirin.turn_id":4,"reirin.step_id":5,"reirin.is_web_search":true,"reirin.web_search_requests":2},"events":[]}
        \\{"type":"span","t":120,"ms":8,"name":"chat model-b","status":"error","attrs":{"error.type":"Timeout","http.response.status_code":503,"reirin.turn_id":4,"reirin.subagent_id":7}}
        \\{"type":"span","t":140,"ms":99,"name":"reirin.gateway /request","status":"ok","attrs":{}}
        \\{"type":"log","t":150,"level":"info","scope":"provider","body":"ignored","attrs":{}}
        \\{"type":"span","t":160,"ms":2,"name":"chat model-c","status":"ok","attrs":{"reirin.turn_id":8,"gen_ai.response.finish_reasons":"stop"}}
    );
    defer fixture.deinit();
    var calls: [8]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 3), snapshotNetworkCalls(.{}, &calls));
    try std.testing.expectEqualStrings("model-a", calls[0].model());
    try std.testing.expectEqual(@as(u32, 12), calls[0].duration_ms);
    try std.testing.expectEqual(@as(u32, 17), calls[0].input_tokens);
    try std.testing.expectEqual(@as(u32, 9), calls[0].output_tokens);
    try std.testing.expect(calls[0].is_web_search);
    try std.testing.expectEqual(@as(u32, 2), calls[0].web_search_requests);
    try std.testing.expectEqual(@as(u64, 5), calls[0].step_id);
    try std.testing.expectEqualStrings("Timeout", calls[1].errorName());
    try std.testing.expectEqualStrings("model-b", calls[1].model());
    try std.testing.expect(calls[1].isError());
    try std.testing.expectEqualStrings("stop", calls[2].terminalStopReason());
    const totals = networkLifetimeStats(.{});
    try std.testing.expectEqual(@as(u64, 3), totals.total_calls);
    try std.testing.expectEqual(@as(u64, 2), totals.ok_calls);
    try std.testing.expectEqual(@as(u64, 1), totals.error_calls);
    try std.testing.expectEqual(@as(u64, 22), totals.total_duration_ms);
    var turns: [4]NetworkTurnRollup = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshotNetworkTurnRollups(.{}, &turns));
    try std.testing.expectEqual(@as(u64, 4), turns[0].turn_id);
    try std.testing.expectEqual(@as(u32, 2), turns[0].calls);
    try std.testing.expectEqual(@as(u32, 1), turns[0].error_calls);
    try std.testing.expectEqual(@as(u32, 1), turns[0].subagent_calls);
    try std.testing.expectEqual(@as(i64, 100), turns[0].first_started_at_ms);
    var tail: [1]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotNetworkCalls(.{}, &tail));
    try std.testing.expectEqualStrings("model-c", tail[0].model());
}

test "diagnostics reader tool payloads require content attributes" {
    var fixture = try TestFixture.init(
        \\{"type":"span","t":1,"ms":3.9,"name":"execute_tool read","status":"ok","attrs":{"gen_ai.tool.name":"read","reirin.tool.outcome":"succeeded","reirin.tool.result_bytes":100}}
        \\{"type":"span","t":2,"ms":4,"name":"execute_tool web_fetch","status":"error","attrs":{"reirin.tool.outcome":"rejected","reirin.subagent_id":6,"gen_ai.tool.call.arguments":"{\"url\":\"https://example.test\"}","gen_ai.tool.call.result":"<content>\nallowed masked content\n</content>"}}
        \\{"type":"span","t":3,"ms":5,"name":"execute_tool shell","status":"error","attrs":{"reirin.tool.outcome":"command_failed"}}
        \\{"type":"span","t":4,"ms":6,"name":"execute_tool other","status":"error","attrs":{}}
    );
    defer fixture.deinit();
    var calls: [8]ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 4), snapshotToolCalls(.{}, &calls));
    try std.testing.expectEqual(@as(u16, 0), calls[0].args_len);
    try std.testing.expectEqual(@as(u16, 0), calls[0].result_len);
    try std.testing.expectEqual(@as(u32, 100), calls[0].result_total_bytes);
    try std.testing.expectEqualStrings("{\"url\":\"https://example.test\"}", calls[1].args());
    try std.testing.expectEqualStrings("allowed masked content", calls[1].result());
    try std.testing.expectEqual(ToolCallOutcome.rejected, calls[1].outcome);
    try std.testing.expectEqual(@as(u64, 6), calls[1].subagent_id);
    try std.testing.expectEqual(ToolCallOutcome.tool_failed, calls[3].outcome);
    const totals = toolCallLifetimeStats(.{});
    try std.testing.expectEqual(@as(u64, 4), totals.total_calls);
    try std.testing.expectEqual(@as(u64, 18), totals.total_duration_ms);
    try std.testing.expectEqual(@as(u64, 1), totals.countFor(.succeeded));
    try std.testing.expectEqual(@as(u64, 1), totals.countFor(.rejected));
    try std.testing.expectEqual(@as(u64, 1), totals.countFor(.command_failed));
    try std.testing.expectEqual(@as(u64, 1), totals.countFor(.tool_failed));
}

test "diagnostics reader selects scoped events and warning problems" {
    var fixture = try TestFixture.init(
        \\{"type":"log","t":10,"level":"info","scope":"context_compaction","event":"committed","body":"removed_turns=2","attrs":{"reirin.turn_id":1,"reirin.step_id":2,"reirin.subagent_id":3}}
        \\{"type":"log","t":11,"level":"error","scope":"context_compaction","event":"transaction_failed","body":"stage=commit err=DiskFull","attrs":{}}
        \\{"type":"log","t":12,"level":"debug","scope":"render","event":"resize","body":"rows=40 cols=120","attrs":{}}
        \\{"type":"log","t":13,"level":"warn","scope":"model_catalog","event":null,"body":"model=unknown","attrs":{"event.name":"lookup","reirin.turn_id":4}}
        \\{"type":"log","t":14,"level":"fatal","scope":"crash","event":null,"body":"panic","attrs":{"reirin.step_id":9}}
        \\{"type":"span","t":15,"ms":1,"name":"chat failed","status":"error","attrs":{}}
    );
    defer fixture.deinit();
    var compactions: [4]CompactionEvent = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshotCompactionEvents(.{}, &compactions));
    try std.testing.expectEqualStrings("committed", compactions[0].name());
    try std.testing.expectEqualStrings("removed_turns=2", compactions[0].detail());
    try std.testing.expectEqual(@as(u64, 3), compactions[0].subagent_id);
    try std.testing.expect(compactions[1].failed);
    var renders: [4]RenderEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotRenderEvents(.{}, &renders));
    try std.testing.expectEqual(RenderKind.resize, renders[0].kind);
    var catalog: [4]ModelCatalogEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotModelCatalogEvents(.{}, &catalog));
    try std.testing.expectEqualStrings("lookup", catalog[0].name());
    try std.testing.expect(catalog[0].failed);
    var problems: [4]Problem = undefined;
    try std.testing.expectEqual(@as(usize, 3), snapshotProblems(.{}, &problems));
    try std.testing.expectEqual(telemetry.Level.err, problems[0].level);
    try std.testing.expectEqualStrings("context_compaction", problems[0].scope());
    try std.testing.expectEqualStrings("stage=commit err=DiskFull", problems[0].body());
    try std.testing.expectEqual(@as(u64, 4), problems[1].turn_id);
    try std.testing.expectEqual(telemetry.Level.fatal, problems[2].level);
    try std.testing.expectEqual(@as(u64, 9), problems[2].step_id);
}

test "diagnostics reader snapshots evict locally but totals retain scanned calls" {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    for (0..70) |index| {
        try bytes.writer.print("{{\"type\":\"span\",\"t\":{d},\"ms\":1,\"name\":\"chat model\",\"status\":\"ok\",\"attrs\":{{\"reirin.turn_id\":{d}}}}}\n", .{ index, index + 1 });
        try bytes.writer.print("{{\"type\":\"span\",\"t\":{d},\"ms\":2,\"name\":\"execute_tool read\",\"status\":\"ok\",\"attrs\":{{}}}}\n", .{index});
        try bytes.writer.print("{{\"type\":\"log\",\"t\":{d},\"level\":\"warn\",\"scope\":\"test\",\"body\":\"bounded\",\"attrs\":{{}}}}\n", .{index});
    }
    var fixture = try TestFixture.init(bytes.written());
    defer fixture.deinit();
    var network: [40]NetworkCall = undefined;
    try std.testing.expectEqual(network_ring_capacity, snapshotNetworkCalls(.{}, &network));
    try std.testing.expectEqual(@as(i64, 38), network[0].started_at_ms);
    var tools: [70]ToolCallMetric = undefined;
    try std.testing.expectEqual(tool_call_ring_capacity, snapshotToolCalls(.{}, &tools));
    try std.testing.expectEqual(@as(i64, 6), tools[0].started_at_ms);
    var problems: [70]Problem = undefined;
    try std.testing.expectEqual(problem_capacity, snapshotProblems(.{}, &problems));
    try std.testing.expectEqual(@as(i64, 6), problems[0].t);
    try std.testing.expectEqual(@as(u64, 70), networkLifetimeStats(.{}).total_calls);
    try std.testing.expectEqual(@as(u64, 70), toolCallLifetimeStats(.{}).total_calls);
    try std.testing.expectEqual(@as(u64, 54), networkLifetimeStats(.{}).evicted_turns);
    var turns: [20]NetworkTurnRollup = undefined;
    try std.testing.expectEqual(network_turn_rollup_capacity, snapshotNetworkTurnRollups(.{}, &turns));
    try std.testing.expectEqual(@as(u64, 55), turns[0].turn_id);
    try std.testing.expectEqual(@as(u64, 70), turns[15].turn_id);
    try fixture.replace("");
    try std.testing.expectEqual(@as(usize, 0), snapshotNetworkCalls(.{}, &network));
    try std.testing.expectEqual(@as(u64, 0), networkLifetimeStats(.{}).total_calls);
    try std.testing.expectEqual(@as(usize, 0), snapshotToolCalls(.{}, &.{}));
}

test "diagnostics reader skips malformed oversized lines and clamps numeric fields" {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    try bytes.writer.writeAll("not json\n[]\n{\"type\":\"span\"\n");
    try bytes.writer.splatByteAll('x', max_line_bytes + 1);
    try bytes.writer.writeAll("\n");
    try bytes.writer.writeAll(
        \\{"type":"span","t":7,"ms":1e100,"name":"chat huge","status":"ok","attrs":{"gen_ai.usage.input_tokens":-1,"gen_ai.usage.output_tokens":1e100}}
        \\{"type":"span","t":8,"ms":-2.5,"name":"chat negative","status":"error","attrs":{}}
    );
    var fixture = try TestFixture.init(bytes.written());
    defer fixture.deinit();
    var calls: [4]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshotNetworkCalls(.{}, &calls));
    try std.testing.expectEqual(std.math.maxInt(u32), calls[0].duration_ms);
    try std.testing.expectEqual(@as(u32, 0), calls[0].input_tokens);
    try std.testing.expectEqual(std.math.maxInt(u32), calls[0].output_tokens);
    try std.testing.expectEqual(@as(u32, 0), calls[1].duration_ms);
    try std.testing.expect(calls[1].isError());
    try std.testing.expectEqualStrings("error", calls[1].errorName());
}

test "diagnostics reader bounds file scan to newest current file bytes" {
    try test_tier.requireSlow();
    var fixture = try TestFixture.init("{\"type\":\"span\",\"t\":1,\"ms\":1,\"name\":\"chat old\",\"attrs\":{}}\n");
    defer fixture.deinit();
    var file = try fixture.tmp.dir.openFile(std.testing.io, "telemetry.jsonl", .{ .mode = .read_write });
    defer file.close(std.testing.io);
    // Sparse padding places the first record beyond the scan budget without a
    // large fixture allocation. It is one discarded oversized/partial line.
    try file.writePositionalAll(std.testing.io, "\n{\"type\":\"span\",\"t\":2,\"ms\":1,\"name\":\"chat current\",\"attrs\":{}}\n", max_file_bytes + 4096);
    var calls: [4]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotNetworkCalls(.{}, &calls));
    try std.testing.expectEqualStrings("current", calls[0].model());
}

test "diagnostics reader shutdown matches latest root and its completed children" {
    var fixture = try TestFixture.init(
        \\{"type":"span","t":10,"ms":5,"name":"reirin.shutdown","trace_id":"11111111111111111111111111111111","span_id":"1111111111111111","parent_span_id":null,"attrs":{}}
        \\{"type":"span","t":101,"ms":2.75,"name":"reirin.shutdown.cancel","trace_id":"22222222222222222222222222222222","span_id":"2222222222222223","parent_span_id":"2222222222222222","attrs":{}}
        \\{"type":"span","t":104,"ms":3,"name":"reirin.shutdown.other","trace_id":"22222222222222222222222222222222","span_id":"2222222222222224","parent_span_id":"1111111111111111","attrs":{}}
        \\{"type":"span","t":105,"ms":4,"name":"reirin.shutdown.close","trace_id":"22222222222222222222222222222222","span_id":"2222222222222225","parent_span_id":"2222222222222222","attrs":{"reirin.shutdown.stage":"close_terminal"}}
        \\{"type":"span","t":100,"ms":10.5,"name":"reirin.shutdown","trace_id":"22222222222222222222222222222222","span_id":"2222222222222222","parent_span_id":null,"attrs":{}}
        \\{"type":"span","t":200,"ms":1,"name":"reirin.shutdown","trace_id":"33333333333333333333333333333333","span_id":"3333333333333333","parent_span_id":"2222222222222222","attrs":{}}
    );
    defer fixture.deinit();
    const report = lastShutdown(fixture.path) orelse return error.TestExpectedShutdown;
    try std.testing.expectEqual(@as(i64, 110), report.recorded_at_ms);
    try std.testing.expectEqual(@as(u64, 10), report.total_ms);
    try std.testing.expectEqual(@as(usize, 2), report.stages_len);
    try std.testing.expectEqualStrings("cancel", report.stages[0].name());
    try std.testing.expectEqual(@as(u64, 2), report.stages[0].step_ms);
    try std.testing.expectEqual(@as(u64, 3), report.stages[0].total_ms);
    try std.testing.expectEqualStrings("close_terminal", report.stages[1].name());
    try std.testing.expectEqual(@as(u64, 9), report.stages[1].total_ms);
    try fixture.replace("{\"type\":\"log\",\"scope\":\"shutdown\",\"body\":\"not a shutdown span\"}\n");
    try std.testing.expect(lastShutdown(fixture.path) == null);
}

test "diagnostics reader shutdown bounds quantized child elapsed to completed root in either order" {
    const Case = struct { root_ms: []const u8, child_t: u8, child_ms: []const u8, recorded_at: i64, total_ms: u64, step_ms: u64, stage_total_ms: u64 };
    const cases = [_]Case{
        .{ .root_ms = "0.128985", .child_t = 101, .child_ms = "0.000689", .recorded_at = 100, .total_ms = 0, .step_ms = 0, .stage_total_ms = 0 },
        .{ .root_ms = "2.128985", .child_t = 102, .child_ms = "1.000689", .recorded_at = 102, .total_ms = 2, .step_ms = 1, .stage_total_ms = 2 },
    };
    for (cases) |case| {
        var root: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer root.deinit();
        try root.writer.print("{{\"type\":\"span\",\"t\":100,\"ms\":{s},\"name\":\"reirin.shutdown\",\"trace_id\":\"22222222222222222222222222222222\",\"span_id\":\"2222222222222222\",\"parent_span_id\":null,\"attrs\":{{}}}}", .{case.root_ms});
        var child: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer child.deinit();
        try child.writer.print("{{\"type\":\"span\",\"t\":{d},\"ms\":{s},\"name\":\"reirin.shutdown.stage\",\"trace_id\":\"22222222222222222222222222222222\",\"span_id\":\"2222222222222223\",\"parent_span_id\":\"2222222222222222\",\"attrs\":{{\"reirin.shutdown.stage\":\"worker_thread_joined\"}}}}", .{ case.child_t, case.child_ms });
        for ([_]bool{ true, false }) |child_first| {
            const first = if (child_first) child.written() else root.written();
            const second = if (child_first) root.written() else child.written();
            const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ first, "\n", second, "\n" });
            defer std.testing.allocator.free(bytes);
            var fixture = try TestFixture.init(bytes);
            defer fixture.deinit();
            const report = lastShutdown(fixture.path) orelse return error.TestExpectedShutdown;
            try std.testing.expectEqual(case.recorded_at, report.recorded_at_ms);
            try std.testing.expectEqual(case.total_ms, report.total_ms);
            try std.testing.expectEqual(@as(usize, 1), report.stages_len);
            try std.testing.expectEqualStrings("worker_thread_joined", report.stages[0].name());
            try std.testing.expectEqual(case.step_ms, report.stages[0].step_ms);
            try std.testing.expectEqual(case.stage_total_ms, report.stages[0].total_ms);
            try std.testing.expect(report.total_ms >= report.stages[0].total_ms);
        }
    }
}

test "diagnostics reader bounds decoded text and recovers after parser budget exhaustion" {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    // This valid line fits the line limit, but its JSON value array exceeds the
    // fixed parse budget. The next line must still be independently readable.
    try bytes.writer.writeAll("{\"type\":\"log\",\"level\":\"warn\",\"scope\":\"discard\",\"attrs\":{\"large\":[");
    try bytes.writer.splatBytesAll("0,", 300_000);
    try bytes.writer.writeAll("0]}}\n{\"type\":\"log\",\"t\":19,\"level\":\"warn\",\"scope\":\"");
    try bytes.writer.splatByteAll('s', 100);
    try bytes.writer.writeAll("\",\"body\":\"");
    try bytes.writer.splatByteAll('b', 700);
    try bytes.writer.writeAll("\",\"attrs\":{}}\n{\"type\":\"log\",\"t\":20,\"level\":\"info\",\"scope\":\"context_compaction\",\"event\":\"committed\",\"body\":\"");
    try bytes.writer.splatByteAll('d', 700);
    try bytes.writer.writeAll("\",\"attrs\":{}}\n");
    var fixture = try TestFixture.init(bytes.written());
    defer fixture.deinit();
    var problems: [4]Problem = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotProblems(.{}, &problems));
    try std.testing.expectEqual(@as(i64, 19), problems[0].t);
    try std.testing.expectEqual(@as(usize, 64), problems[0].scope().len);
    try std.testing.expectEqual(@as(usize, 512), problems[0].body().len);
    var events: [2]CompactionEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotCompactionEvents(.{}, &events));
    try std.testing.expectEqual(@as(usize, 512), events[0].detail().len);
    try std.testing.expect(events[0].truncated);
}

test "diagnostics reader shutdown keeps bounded stages with safe large durations" {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    for (0..20) |index| {
        try bytes.writer.print("{{\"type\":\"span\",\"t\":{d},\"ms\":1,\"name\":\"reirin.shutdown.stage_{d}\",\"trace_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"parent_span_id\":\"aaaaaaaaaaaaaaaa\",\"attrs\":{{}}}}\n", .{ index + 1, index });
    }
    try bytes.writer.writeAll("{\"type\":\"span\",\"t\":1,\"ms\":1e100,\"name\":\"reirin.shutdown\",\"trace_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"span_id\":\"aaaaaaaaaaaaaaaa\",\"parent_span_id\":null,\"attrs\":{}}\n");
    var fixture = try TestFixture.init(bytes.written());
    defer fixture.deinit();
    const report = lastShutdown(fixture.path) orelse return error.TestExpectedShutdown;
    try std.testing.expectEqual(@as(usize, 16), report.stages_len);
    try std.testing.expectEqualStrings("stage_4", report.stages[0].name());
    try std.testing.expectEqualStrings("stage_19", report.stages[15].name());
    try std.testing.expectEqual(std.math.maxInt(u64), report.total_ms);
    try std.testing.expectEqual(std.math.maxInt(i64), report.recorded_at_ms);
    try fixture.tmp.dir.deleteFile(std.testing.io, "telemetry.jsonl");
    try std.testing.expect(lastShutdown(fixture.path) == null);
    var calls: [1]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 0), snapshotNetworkCalls(.{}, &calls));
}

test "diagnostics explicit session queries never read another sessions log" {
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var previous_path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous_path = telemetry.logPathOverride(&previous_path_buffer);
    telemetry.setLogPath("");
    defer telemetry.setLogPath(previous_path);
    try test_env.writeTempFile(&home.tmp, ".reirin/sessions/query-a/logs/telemetry.jsonl", "{\"type\":\"span\",\"t\":1,\"ms\":2,\"name\":\"chat model-a\",\"status\":\"ok\",\"attrs\":{}}\n");
    try test_env.writeTempFile(&home.tmp, ".reirin/sessions/query-b/logs/telemetry.jsonl", "{\"type\":\"span\",\"t\":2,\"ms\":3,\"name\":\"chat model-b\",\"status\":\"ok\",\"attrs\":{}}\n");
    const first: telemetry.Context = .{ .session_id = "query-a" };
    const second: telemetry.Context = .{ .session_id = "query-b" };
    var calls: [2]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotNetworkCalls(first, &calls));
    try std.testing.expectEqualStrings("model-a", calls[0].model());
    try std.testing.expectEqual(@as(usize, 1), snapshotNetworkCalls(second, &calls));
    try std.testing.expectEqualStrings("model-b", calls[0].model());
    try std.testing.expectEqual(@as(u64, 2), networkLifetimeStats(first).total_duration_ms);
    try std.testing.expectEqual(@as(u64, 3), networkLifetimeStats(second).total_duration_ms);
    try std.testing.expectEqual(@as(usize, 0), snapshotNetworkCalls(.{}, &calls));
}
