//! Clean-context closeout counterexample gate.
//! Runs an isolated, read-only audit turn against the verbatim user request and
//! changed workspace files (never receiving parent reasoning_content or tool
//! history). Only a concrete, tool-evidenced counterexample or primary-source
//! contradiction can reject closeout; all other outcomes fail open to pass.
const std = @import("std");
const io_mod = @import("../../shared/io.zig");
const mem_utils = @import("../../shared/mem_utils.zig");
const types = @import("../../shared/types.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const session_usage = @import("../../session/session_usage.zig");
const stream_provider = @import("../stream_provider.zig");
const gateway_step = @import("gateway_step.zig");
const runtime_execution_memory = @import("execution_memory.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const tool_registry_mod = @import("../../tooling/tool_dispatch.zig");
const turn_evidence = @import("../turn_evidence.zig");
const Allocator = std.mem.Allocator;

pub const max_audit_steps: usize = 12;
pub const default_audit_wall_ms: i64 = 180 * std.time.ms_per_s;
pub const min_parent_remaining_ms: i64 = 60 * std.time.ms_per_s;
const max_diff_bytes: usize = 48 * 1024;
const max_tool_output_bytes: usize = 16 * 1024;
const max_output_capture_bytes: usize = 128 * 1024;

pub const allowed_tool_names = [_][]const u8{
    "read_file",
    "glob_files",
    "grep_files",
    "web_fetch",
    "shell",
};

pub const auditor_system_prompt =
    "<role>\n" ++
    "You are an independent, clean-context contract auditor. You did not write the implementation and must not trust self-reported test claims. Check whether the workspace deliverables satisfy every literal requirement in <original_request> and primary domain conventions or docs.\n" ++
    "</role>\n\n" ++
    "<rules>\n" ++
    "Inspect the changed files and run read-only verification checks (using temporary files outside the project if needed) or fetch primary documentation if external rules apply. Never modify project files.\n" ++
    "Do not raise speculative edge-case checklists, style comments, or unverified doubts. Only fail when you executed a concrete counterexample or verified a primary-source contradiction.\n" ++
    "</rules>\n\n" ++
    "<output>\n" ++
    "Return only a single <audit_verdict> block with no surrounding prose.\n" ++
    "If deliverables pass or no concrete counterexample is proven, output <audit_verdict><verdict>pass</verdict></audit_verdict>.\n" ++
    "Only if you executed a concrete counterexample or verified a primary-source contradiction, output <audit_verdict><verdict>fail</verdict><violated_clause>exact requirement</violated_clause><reproducer>exact command or primary doc URL/quote</reproducer><observed_vs_expected>actual observed output vs required behavior</observed_vs_expected></audit_verdict>.\n" ++
    "</output>";

pub const AuditRequest = struct {
    original_prompts: []const []const u8,
    changed_files: []const []const u8,
    candidate_final: []const u8,
    workspace_root: []const u8,
    model: []const u8,
    turn_deadline_ms: ?i64 = null,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: telemetry.Context = .{},
};

pub const Failure = struct {
    violated_clause: []const u8,
    reproducer: []const u8,
    observed_vs_expected: []const u8,
};

pub const Verdict = union(enum) {
    pass,
    fail: Failure,
};

pub const ToolExecutor = struct {
    ctx: *anyopaque,
    execute_fn: *const fn (ctx: *anyopaque, alloc: Allocator, call: types.ToolCall) anyerror![]u8,
};

pub const RunConfig = struct {
    stream_provider: stream_provider.Provider,
    credential: types.CredentialLease,
    session_id: ?[]const u8 = null,
    tools: stream_provider.ToolSelection,
    tool_executor: ToolExecutor,
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    usage: ?*session_usage.Usage = null,
    usage_allocator: Allocator = std.heap.c_allocator,
    diff_summary: ?[]const u8 = null,
};

pub fn isAllowedAuditTool(name: []const u8) bool {
    for (allowed_tool_names) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

pub fn selectAuditTools(
    alloc: Allocator,
    registry: tool_registry_mod.Registry,
    allow_shell: bool,
) Allocator.Error!stream_provider.ToolSelection {
    var names: std.ArrayList([]const u8) = .empty;
    var functions: std.ArrayList(model_tool_schema.FunctionSchema) = .empty;
    for (allowed_tool_names) |name| {
        if (std.mem.eql(u8, name, "shell") and !allow_shell) continue;
        const spec = registry.lookup(name) orelse continue;
        if (spec.provider_executed) continue;
        try names.append(alloc, name);
        try functions.append(alloc, spec.model_schema);
    }
    return .{
        .registry = registry,
        .advertised_names = try names.toOwnedSlice(alloc),
        .advertised_functions = try functions.toOwnedSlice(alloc),
    };
}

/// Returns whether a turn's remaining deadline leaves enough wall clock for both
/// an independent audit and a targeted fix pass if needed.
pub fn hasDeadlineHeadroom(turn_deadline_ms: ?i64) bool {
    const deadline = turn_deadline_ms orelse return true;
    return deadline - io_mod.awakeMillis() > min_parent_remaining_ms;
}

const turn_context_open = "<reirin-turn-context>";
const turn_context_close = "</reirin-turn-context>";
const compact_turn_context_prefix = "<turn_context";
const compact_turn_context_close = "</turn_context>";

fn isCompactTurnContextStart(rest: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, compact_turn_context_prefix)) return false;
    if (rest.len == compact_turn_context_prefix.len) return false;
    return switch (rest[compact_turn_context_prefix.len]) {
        ' ', '\t', '\r', '\n', '/', '>' => true,
        else => false,
    };
}

fn stripTurnContext(alloc: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, turn_context_open) == null and
        std.mem.find(u8, text, compact_turn_context_prefix) == null)
    {
        return alloc.dupe(u8, text);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], turn_context_open)) {
            if (std.mem.findPos(u8, text, i + turn_context_open.len, turn_context_close)) |close_pos| {
                i = close_pos + turn_context_close.len;
            } else {
                break;
            }
            continue;
        }
        if (isCompactTurnContextStart(text[i..])) {
            if (std.mem.findScalarPos(u8, text, i + compact_turn_context_prefix.len, '>')) |gt_pos| {
                if (gt_pos > i and text[gt_pos - 1] == '/') {
                    i = gt_pos + 1;
                    continue;
                }
                if (std.mem.findPos(u8, text, gt_pos + 1, compact_turn_context_close)) |close_pos| {
                    i = close_pos + compact_turn_context_close.len;
                    continue;
                }
            }
        }
        out.writer.writeByte(text[i]) catch return error.OutOfMemory;
        i += 1;
    }
    return out.toOwnedSlice();
}

/// Collects verbatim user requests from turn history plus the active prompt,
/// mirroring `review_scope.originalRequests` (excluding host continuations,
/// reminders, permission feedback, and compaction handoffs).
pub fn collectOriginalPrompts(
    alloc: Allocator,
    history: []const types.ChatMessage,
    current_prompt: []const u8,
) Allocator.Error![]const []const u8 {
    var prompts: std.ArrayList([]const u8) = .empty;
    for (history) |message| {
        if (message.role != .user or message.host_continuation or message.host_reminder != null or
            message.permission_feedback or message.context_origin == .handoff or message.steering_delivery == .parent_agent) continue;
        const content = message.content orelse continue;
        const cleaned = try stripTurnContext(alloc, content);
        const trimmed = std.mem.trim(u8, cleaned, " \t\r\n");
        if (trimmed.len == 0) continue;
        try prompts.append(alloc, trimmed);
    }
    const cleaned_current = try stripTurnContext(alloc, current_prompt);
    const trimmed_current = std.mem.trim(u8, cleaned_current, " \t\r\n");
    if (trimmed_current.len > 0) {
        try prompts.append(alloc, trimmed_current);
    }
    return prompts.toOwnedSlice(alloc);
}

/// Extracts host-observed mutated file paths from the current turn's suffix.
pub fn collectChangedFiles(
    alloc: Allocator,
    within_turn_suffix: []const types.ChatMessage,
    workspace_root: []const u8,
) Allocator.Error![]const []const u8 {
    var scratch_arena: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const memory = runtime_execution_memory.buildExecutionMemory(scratch, within_turn_suffix) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const card = try turn_evidence.build(scratch, &memory, workspace_root);
    var out: std.ArrayList([]const u8) = .empty;
    for (card.files_changed) |path| {
        try out.append(alloc, try alloc.dupe(u8, path));
    }
    return out.toOwnedSlice(alloc);
}

pub fn buildAuditUserPrompt(alloc: Allocator, request: AuditRequest, diff_summary: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("<changed_files>\n");
    if (request.changed_files.len == 0) {
        try out.writer.writeAll("(workspace mutated via shell; inspect workspace files directly)\n");
    } else {
        for (request.changed_files) |path| {
            try out.writer.print("- {s}\n", .{path});
        }
    }
    try out.writer.writeAll("</changed_files>\n");
    if (diff_summary) |diff| {
        const trimmed = std.mem.trim(u8, diff, " \t\r\n");
        if (trimmed.len > 0) {
            const bound = utf8Prefix(trimmed, max_diff_bytes);
            try out.writer.writeAll("\n<workspace_diff>\n");
            if (bound < trimmed.len) {
                try writeDiffFileList(alloc, &out.writer, trimmed);
            }
            try out.writer.writeAll(trimmed[0..bound]);
            if (bound < trimmed.len) try out.writer.writeAll("\n[diff truncated]");
            try out.writer.writeAll("\n</workspace_diff>\n");
        }
    }
    try out.writer.writeAll("\n<original_request>\n");
    for (request.original_prompts, 0..) |prompt, idx| {
        if (idx > 0) try out.writer.writeAll("\n---\n");
        try out.writer.writeAll(prompt);
    }
    try out.writer.writeAll("\n</original_request>\n");
    return out.toOwnedSlice();
}

const RawVerdict = struct {
    verdict: []const u8,
    violated_clause: ?[]const u8 = null,
    reproducer: ?[]const u8 = null,
    observed_vs_expected: ?[]const u8 = null,
};

fn extractXmlTag(text: []const u8, comptime open_tag: []const u8, comptime close_tag: []const u8) ?[]const u8 {
    const start_pos = std.mem.find(u8, text, open_tag) orelse return null;
    const body_start = start_pos + open_tag.len;
    const rel_end = std.mem.find(u8, text[body_start..], close_tag) orelse return null;
    return std.mem.trim(u8, text[body_start .. body_start + rel_end], " \t\r\n");
}

/// Hard-evidence gate: only accepts `fail` when at least one independent tool
/// call actually ran AND all three concrete evidence fields are non-empty.
/// Accepts both clean XML `<audit_verdict>` and legacy JSON verdict envelopes;
/// all malformed, prose-only, or unsubstantiated outputs fail open to `.pass`.
pub fn parseVerdict(alloc: Allocator, raw_text: []const u8, tool_steps_executed: usize) Allocator.Error!Verdict {
    if (tool_steps_executed == 0) return .pass;
    if (extractXmlTag(raw_text, "<verdict>", "</verdict>")) |xml_verdict| {
        if (!std.ascii.eqlIgnoreCase(xml_verdict, "fail")) return .pass;
        const clause = extractXmlTag(raw_text, "<violated_clause>", "</violated_clause>") orelse "";
        const repro = extractXmlTag(raw_text, "<reproducer>", "</reproducer>") orelse "";
        const obs = extractXmlTag(raw_text, "<observed_vs_expected>", "</observed_vs_expected>") orelse "";
        if (clause.len == 0 or repro.len == 0 or obs.len == 0) return .pass;
        return .{ .fail = .{
            .violated_clause = try alloc.dupe(u8, clause),
            .reproducer = try alloc.dupe(u8, repro),
            .observed_vs_expected = try alloc.dupe(u8, obs),
        } };
    }
    const json_slice = extractJsonObject(raw_text) orelse return .pass;
    const parsed = std.json.parseFromSliceLeaky(RawVerdict, alloc, json_slice, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .pass,
    };
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parsed.verdict, " \t\r\n"), "fail")) return .pass;
    const clause = std.mem.trim(u8, parsed.violated_clause orelse "", " \t\r\n");
    const repro = std.mem.trim(u8, parsed.reproducer orelse "", " \t\r\n");
    const obs = std.mem.trim(u8, parsed.observed_vs_expected orelse "", " \t\r\n");
    if (clause.len == 0 or repro.len == 0 or obs.len == 0) return .pass;
    return .{ .fail = .{
        .violated_clause = clause,
        .reproducer = repro,
        .observed_vs_expected = obs,
    } };
}

pub fn buildContinuationMessage(alloc: Allocator, failure: Failure) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<audit_feedback>\n" ++
            "Independent contract audit found a concrete discrepancy.\n" ++
            "<violated_clause>{s}</violated_clause>\n" ++
            "<reproducer>{s}</reproducer>\n" ++
            "<observed_vs_expected>{s}</observed_vs_expected>\n" ++
            "Fix the underlying defect directly and re-verify before finishing.\n" ++
            "</audit_feedback>",
        .{ failure.violated_clause, failure.reproducer, failure.observed_vs_expected },
    );
}

/// Runs a bounded, clean-context audit loop using only read-only tools.
/// Fails open to `.pass` on transport/provider/step exhaustion; propagates only
/// cancellation and OOM.
pub fn runCleanAudit(alloc: Allocator, request: AuditRequest, config: RunConfig) anyerror!Verdict {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (!hasDeadlineHeadroom(request.turn_deadline_ms)) return .pass;

    const now_ms = io_mod.awakeMillis();
    const audit_budget_ms: i64 = if (request.turn_deadline_ms) |turn_deadline| blk: {
        const usable = (turn_deadline - now_ms) - min_parent_remaining_ms;
        if (usable <= 5 * std.time.ms_per_s) return .pass;
        break :blk @min(default_audit_wall_ms, usable);
    } else default_audit_wall_ms;
    var deadline = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    deadline.raw.nanoseconds += @as(i96, audit_budget_ms) * std.time.ns_per_ms;

    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = auditor_system_prompt }};
    const initial_user = try buildAuditUserPrompt(alloc, request, config.diff_summary);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try messages.append(alloc, .{ .role = .user, .content = initial_user });

    var tool_steps_executed: usize = 0;
    for (0..max_audit_steps + 1) |step_idx| {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        const remaining_ns = deadline.raw.nanoseconds - std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.nanoseconds;
        if (remaining_ns <= 0) return .pass;

        const final_verdict_only = step_idx == max_audit_steps;
        var capture = Capture{ .alloc = alloc };
        defer capture.text.deinit(alloc);
        var delivery = gateway_step.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var response = gateway_step.streamModelCompletion(config.stream_provider, alloc, .{
            .credential = config.credential,
            .session_id = config.session_id,
            .model = request.model,
            .retry_count = 0,
            .instructions = &instructions,
            .messages = messages.items,
            .tools = config.tools,
            .tool_choice = if (final_verdict_only) .none else .auto,
            .provider_options = config.provider_options,
            .budget = .{ .deadline = deadline, .cancel_flag = request.cancel_flag },
            .deadline = deadline,
            .content_capture_limit = max_output_capture_bytes + 1,
            .trace_ctx = request.trace_ctx,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &capture, .emit_fn = Capture.onEvent },
            .cancel_flag = request.cancel_flag,
        }, config.usage, config.usage_allocator) catch |err| switch (err) {
            error.OutOfMemory, error.Cancelled => return err,
            else => {
                telemetry.log(.warn, "agent", request.trace_ctx, "closeout audit provider failed err={s}", .{@errorName(err)});
                return .pass;
            },
        };
        defer response.deinit(alloc);
        if (response == .failed) {
            telemetry.log(.warn, "agent", request.trace_ctx, "closeout audit provider returned failure", .{});
            return .pass;
        }

        const completion = response.completed.completion;
        const text = if (capture.observed > 0) capture.text.items else completion.content orelse "";
        if (final_verdict_only or completion.tool_calls.len == 0) {
            const verdict = try parseVerdict(alloc, text, tool_steps_executed);
            telemetry.event(.info, "agent", "closeout_audit_completed", request.trace_ctx, "tool_steps={d} verdict={s}", .{ tool_steps_executed, @tagName(verdict) });
            return verdict;
        }

        const duped_calls = try types.dupeToolCallSlice(alloc, completion.tool_calls);
        const duped_replay: ?types.ProviderReplay = if (completion.provider_state_json) |state_json|
            if (config.stream_provider.provider_id) |pid| .{
                .source = .{ .provider = pid, .model = request.model },
                .parts_json = try alloc.dupe(u8, state_json),
            } else null
        else
            null;
        try messages.append(alloc, .{
            .role = .assistant,
            .content = if (text.len > 0) try alloc.dupe(u8, text) else null,
            .tool_calls = duped_calls,
            .provider_replay = duped_replay,
        });

        for (duped_calls) |call| {
            if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
            if (!isAllowedAuditTool(call.name)) {
                try messages.append(alloc, .{
                    .role = .tool,
                    .tool_call_id = call.id,
                    .tool_name = call.name,
                    .tool_result_status = .failure,
                    .content = "Denied: closeout auditor is read-only; project edits are not permitted.",
                });
                continue;
            }
            const raw_output = config.tool_executor.execute_fn(config.tool_executor.ctx, alloc, call) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => try std.fmt.allocPrint(alloc, "tool failed: {s}", .{@errorName(err)}),
            };
            tool_steps_executed += 1;
            const bounded_len = utf8Prefix(raw_output, max_tool_output_bytes);
            const tool_text = if (bounded_len < raw_output.len)
                try std.fmt.allocPrint(alloc, "{s}\n[audit tool output truncated]", .{raw_output[0..bounded_len]})
            else
                raw_output;
            try messages.append(alloc, .{
                .role = .tool,
                .tool_call_id = call.id,
                .tool_name = call.name,
                .tool_result_status = .success,
                .content = tool_text,
            });
        }
    }
    return .pass;
}

const Capture = struct {
    alloc: Allocator,
    text: std.ArrayList(u8) = .empty,
    observed: usize = 0,

    fn onEvent(raw: *anyopaque, event: stream_provider.Event) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .content_delta => |delta| {
                self.observed += delta.len;
                const remaining = max_output_capture_bytes -| self.text.items.len;
                if (remaining > 0) try self.text.appendSlice(self.alloc, delta[0..@min(delta.len, remaining)]);
            },
            else => {},
        }
    }
};

fn extractJsonObject(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const start = std.mem.findScalar(u8, trimmed, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, trimmed, '}') orelse return null;
    if (end <= start) return null;
    return trimmed[start .. end + 1];
}

fn utf8Prefix(text: []const u8, limit: usize) usize {
    var cut = @min(limit, text.len);
    while (cut > 0 and cut < text.len and text[cut] & 0xc0 == 0x80) cut -= 1;
    return cut;
}

fn writeDiffFileList(alloc: Allocator, writer: *std.Io.Writer, diff: []const u8) !void {
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);

    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw_line| {
        const path = extractDiffHeaderPath(raw_line) orelse continue;
        const gop = try seen.getOrPut(alloc, path);
        if (!gop.found_existing) {
            try files.append(alloc, path);
        }
    }
    if (files.items.len == 0) return;

    try writer.print("Changed files in diff ({d}):\n", .{files.items.len});
    for (files.items) |path| {
        try writer.print("- {s}\n", .{path});
    }
    try writer.writeByte('\n');
}

fn extractDiffHeaderPath(raw_line: []const u8) ?[]const u8 {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (std.mem.startsWith(u8, line, "diff --git ")) {
        const rest = line["diff --git ".len..];
        if (std.mem.find(u8, rest, " b/")) |pos| {
            const path = rest[pos + 3 ..];
            if (path.len > 0) return path;
        }
        if (std.mem.find(u8, rest, " \"b/")) |pos| {
            const path = std.mem.trimEnd(u8, rest[pos + 4 ..], "\"");
            if (path.len > 0) return path;
        }
        return null;
    }
    if (std.mem.startsWith(u8, line, "+++ b/")) {
        const path = line["+++ b/".len..];
        if (path.len > 0) return path;
    } else if (std.mem.startsWith(u8, line, "+++ \"b/")) {
        const path = std.mem.trimEnd(u8, line["+++ \"b/".len..], "\"");
        if (path.len > 0) return path;
    }
    return null;
}

test "parseVerdict enforces hard evidence gate and fails open on armchair or incomplete failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Pure prose / armchair fail with 0 executed tool calls must fail open to pass.
    const armchair = "{\"verdict\":\"fail\",\"violated_clause\":\"x\",\"reproducer\":\"y\",\"observed_vs_expected\":\"z\"}";
    try std.testing.expect((try parseVerdict(alloc, armchair, 0)) == .pass);

    // Missing any concrete evidence field must fail open to pass.
    const missing_repro = "{\"verdict\":\"fail\",\"violated_clause\":\"5' clamp\",\"reproducer\":\"\",\"observed_vs_expected\":\"0 vs 1\"}";
    try std.testing.expect((try parseVerdict(alloc, missing_repro, 2)) == .pass);

    // Concrete fenced JSON with tool evidence succeeds as fail.
    const fenced =
        \\```json
        \\{"verdict":"fail","violated_clause":"5' clamp >= 1","reproducer":"python3 -c 'check()'","observed_vs_expected":"got 0, expected >= 1"}
        \\```
    ;
    const verdict = try parseVerdict(alloc, fenced, 2);
    try std.testing.expect(verdict == .fail);
    try std.testing.expectEqualStrings("5' clamp >= 1", verdict.fail.violated_clause);
    try std.testing.expectEqualStrings("python3 -c 'check()'", verdict.fail.reproducer);
    try std.testing.expectEqualStrings("got 0, expected >= 1", verdict.fail.observed_vs_expected);

    // Explicit pass and malformed prose fail open to pass.
    try std.testing.expect((try parseVerdict(alloc, "{\"verdict\":\"pass\"}", 3)) == .pass);
    try std.testing.expect((try parseVerdict(alloc, "Everything looks fine.", 3)) == .pass);

    // Clean XML verdict format works for both fail and pass.
    const xml_fail =
        "<audit_verdict><verdict>fail</verdict><violated_clause>M-066 included</violated_clause>" ++
        "<reproducer>python3 check.py</reproducer><observed_vs_expected>46/47 rows, missing M-066</observed_vs_expected></audit_verdict>";
    const xml_verdict = try parseVerdict(alloc, xml_fail, 2);
    try std.testing.expect(xml_verdict == .fail);
    try std.testing.expectEqualStrings("M-066 included", xml_verdict.fail.violated_clause);
    try std.testing.expectEqualStrings("python3 check.py", xml_verdict.fail.reproducer);
    try std.testing.expectEqualStrings("46/47 rows, missing M-066", xml_verdict.fail.observed_vs_expected);
    try std.testing.expect((try parseVerdict(alloc, "<audit_verdict><verdict>pass</verdict></audit_verdict>", 2)) == .pass);
    try std.testing.expect((try parseVerdict(alloc, xml_fail, 0)) == .pass);
}

test "collectOriginalPrompts excludes host continuations reminders and feedback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const history = [_]types.ChatMessage{
        .{ .role = .user, .content = "<turn_context root=\"/app\" cwd=\"/app\"/>\n\nOriginal task prompt\n\n<reirin-turn-context>\nworkspace_root: /app\n</reirin-turn-context>" },
        .{ .role = .assistant, .content = "working" },
        .{ .role = .user, .content = "Continue", .host_continuation = true },
        .{ .role = .user, .content = "Denied", .permission_feedback = true },
        .{ .role = .user, .content = "Handoff", .context_origin = .handoff },
    };
    const prompts = try collectOriginalPrompts(alloc, &history, "<turn_context root=\"/app\" cwd=\"/app\"/>\nFollow-up constraint");
    try std.testing.expectEqual(@as(usize, 2), prompts.len);
    try std.testing.expectEqualStrings("Original task prompt", prompts[0]);
    try std.testing.expectEqualStrings("Follow-up constraint", prompts[1]);
}

test "runCleanAudit enforces read-only tool allowlist and returns evidenced fail" {
    const Fake = struct {
        step: usize = 0,
        executed_tools: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            request.delivery.markPossiblySent();
            self.step += 1;
            if (self.step == 1) {
                return .{ .completed = .{ .completion = .{
                    .tool_calls = &.{
                        .{ .id = "c1", .name = "write_file", .arguments_json = "{\"path\":\"x\",\"content\":\"bad\"}" },
                        .{ .id = "c2", .name = "read_file", .arguments_json = "{\"path\":\"primers.fasta\"}" },
                    },
                    .finish_reason = .tool_calls,
                } } };
            }
            // Verify write_file was denied and read_file ran.
            var saw_denied = false;
            for (request.messages) |m| {
                if (m.role == .tool and m.tool_call_id != null and std.mem.eql(u8, m.tool_call_id.?, "c1")) {
                    saw_denied = m.tool_result_status == .failure;
                }
            }
            try std.testing.expect(saw_denied);
            return .{ .completed = .{ .completion = .{
                .content = "{\"verdict\":\"fail\",\"violated_clause\":\"5' clamp >= 1\",\"reproducer\":\"read primers.fasta\",\"observed_vs_expected\":\"primer starts at GGTCTC (0 clamp)\"}",
                .finish_reason = .stop,
            } } };
        }

        fn execTool(raw: ?*anyopaque, alloc: Allocator, call: types.ToolCall) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqualStrings("read_file", call.name);
            self.executed_tools += 1;
            return alloc.dupe(u8, ">p1\nGGTCTCAATGC\n");
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fake: Fake = .{};
    var cancel = std.atomic.Value(bool).init(false);
    const verdict = try runCleanAudit(alloc, .{
        .original_prompts = &.{"Design BsaI primers satisfying NEB requirements."},
        .changed_files = &.{"primers.fasta"},
        .candidate_final = "All checks pass.",
        .workspace_root = "/tmp",
        .model = "test-model",
        .cancel_flag = &cancel,
    }, .{
        .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
        .credential = .{ .direct = .{ .secret_bytes = "k" } },
        .tools = .{ .registry = undefined },
        .tool_executor = .{ .ctx = &fake, .execute_fn = Fake.execTool },
    });
    try std.testing.expectEqual(@as(usize, 1), fake.executed_tools);
    try std.testing.expect(verdict == .fail);
    try std.testing.expectEqualStrings("5' clamp >= 1", verdict.fail.violated_clause);
    const cont = try buildContinuationMessage(alloc, verdict.fail);
    try std.testing.expect(std.mem.find(u8, cont, "Independent contract audit") != null);
}

test "selectAuditTools pairs every advertised name with exactly one function schema" {
    const Dummy = struct {
        fn decode(_: tool_registry_mod.DispatchContext, _: []const u8) tool_registry_mod.DispatchError!tool_registry_mod.DecodeResult {
            return error.InvalidToolArguments;
        }
        fn call(_: tool_registry_mod.DispatchContext, _: tool_registry_mod.ToolInput) tool_registry_mod.DispatchError!tool_registry_mod.ToolResult {
            return .{ .success = &.{} };
        }
        fn readsOnly(_: tool_registry_mod.ToolInput) bool {
            return true;
        }
        fn irreversible(_: tool_registry_mod.ToolInput) bool {
            return false;
        }
        fn tool(name: []const u8, kind: tool_registry_mod.ExecutorKind) tool_registry_mod.Tool {
            return .{
                .name = name,
                .description = name,
                .executor_kind = kind,
                .model_schema = .{
                    .name = name,
                    .description = name,
                    .input_schema = .{ .properties = &.{}, .required = &.{} },
                },
                .decode = decode,
                .call = call,
                .reads_only_fn = readsOnly,
                .irreversible_fn = irreversible,
            };
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const reg = tool_registry_mod.Registry{ .tools = &.{
        Dummy.tool("read_file", .read_file),
        Dummy.tool("shell", .terminal),
        Dummy.tool("write_file", .write_file),
    } };
    const restricted = try selectAuditTools(alloc, reg, false);
    try std.testing.expectEqual(@as(usize, 1), restricted.advertised_names.len);
    try std.testing.expectEqual(@as(usize, 1), restricted.advertised_functions.len);
    try std.testing.expect(restricted.advertisedFunction("read_file") != null);
    try std.testing.expect(restricted.advertisedFunction("shell") == null);
    try std.testing.expect(restricted.advertisedFunction("write_file") == null);

    const full = try selectAuditTools(alloc, reg, true);
    try std.testing.expectEqual(@as(usize, 2), full.advertised_names.len);
    try std.testing.expectEqual(@as(usize, 2), full.advertised_functions.len);
    try std.testing.expect(full.advertisedFunction("shell") != null);
}

test "runCleanAudit issues final tool_choice none verdict step after exhausting tool budget" {
    const Fake = struct {
        calls: usize = 0,
        saw_none_choice: bool = false,

        fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            request.delivery.markPossiblySent();
            self.calls += 1;
            if (request.tool_choice == .none) {
                self.saw_none_choice = true;
                for (request.messages[1..]) |m| {
                    try std.testing.expect(m.role != .user);
                }
                return .{ .completed = .{ .completion = .{
                    .content = "{\"verdict\":\"fail\",\"violated_clause\":\"min_new_tokens\",\"reproducer\":\"python3 /tmp/probe.py\",\"observed_vs_expected\":\"got Paris, expected Paris Paris\"}",
                    .finish_reason = .stop,
                } } };
            }
            return .{ .completed = .{ .completion = .{
                .tool_calls = &.{.{ .id = "r1", .name = "read_file", .arguments_json = "{\"path\":\"a.py\"}" }},
                .finish_reason = .tool_calls,
            } } };
        }

        fn execTool(_: *anyopaque, alloc: Allocator, _: types.ToolCall) anyerror![]u8 {
            return alloc.dupe(u8, "code");
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fake: Fake = .{};
    var cancel = std.atomic.Value(bool).init(false);
    const verdict = try runCleanAudit(alloc, .{
        .original_prompts = &.{"Parity required."},
        .changed_files = &.{"a.py"},
        .candidate_final = "Done.",
        .workspace_root = "/tmp",
        .model = "test-model",
        .cancel_flag = &cancel,
    }, .{
        .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
        .credential = .{ .direct = .{ .secret_bytes = "k" } },
        .tools = .{ .registry = undefined },
        .tool_executor = .{ .ctx = &fake, .execute_fn = Fake.execTool },
    });
    try std.testing.expect(fake.saw_none_choice);
    try std.testing.expectEqual(@as(usize, max_audit_steps + 1), fake.calls);
    try std.testing.expect(verdict == .fail);
    try std.testing.expectEqualStrings("min_new_tokens", verdict.fail.violated_clause);
}

test "auditor system prompt avoids hardcoded /tmp path" {
    try std.testing.expect(std.mem.find(u8, auditor_system_prompt, "/tmp") == null);
    try std.testing.expect(std.mem.find(u8, auditor_system_prompt, "read-only verification checks") != null);
}

test "buildAuditUserPrompt keeps diffs up to 48 KiB and prepends full file list when truncated" {
    const alloc = std.testing.allocator;
    var cancel = std.atomic.Value(bool).init(false);
    const req: AuditRequest = .{
        .original_prompts = &.{"Refactor module boundaries."},
        .changed_files = &.{"src/first.zig"},
        .candidate_final = "Refactored cleanly.",
        .workspace_root = "/workspace",
        .model = "test-model",
        .cancel_flag = &cancel,
    };

    // 20 KiB diff (above old 16 KiB limit, below 48 KiB limit) is not truncated.
    const medium_pad = try alloc.alloc(u8, 20 * 1024);
    defer alloc.free(medium_pad);
    @memset(medium_pad, 'a');
    const medium_diff = try std.fmt.allocPrint(alloc, "diff --git a/src/first.zig b/src/first.zig\n+++ b/src/first.zig\n+{s}\n", .{medium_pad});
    defer alloc.free(medium_diff);

    const medium_prompt = try buildAuditUserPrompt(alloc, req, medium_diff);
    defer alloc.free(medium_prompt);
    try std.testing.expect(std.mem.find(u8, medium_prompt, "[diff truncated]") == null);
    try std.testing.expect(std.mem.find(u8, medium_prompt, "Changed files in diff") == null);

    // Diff exceeding 48 KiB prepends deduplicated paths from both diff --git and +++ b/ headers,
    // including files appearing beyond the 48 KiB truncation cutoff.
    const large_pad = try alloc.alloc(u8, max_diff_bytes + 1024);
    defer alloc.free(large_pad);
    @memset(large_pad, 'b');
    const large_diff = try std.fmt.allocPrint(
        alloc,
        "diff --git a/src/first.zig b/src/first.zig\n" ++
            "--- a/src/first.zig\n" ++
            "+++ b/src/first.zig\n" ++
            "+{s}\n" ++
            "diff --git a/src/tail_only.zig b/src/tail_only.zig\n" ++
            "--- a/src/tail_only.zig\n" ++
            "+++ b/src/tail_only.zig\n" ++
            "+tail\n" ++
            "+++ b/src/unified_only.zig\n" ++
            "+more\n",
        .{large_pad},
    );
    defer alloc.free(large_diff);

    const large_prompt = try buildAuditUserPrompt(alloc, req, large_diff);
    defer alloc.free(large_prompt);
    const diff_start = std.mem.find(u8, large_prompt, "<workspace_diff>\n").?;
    const header_pos = std.mem.find(u8, large_prompt, "Changed files in diff (3):\n- src/first.zig\n- src/tail_only.zig\n- src/unified_only.zig\n\n").?;
    const body_pos = std.mem.find(u8, large_prompt, "diff --git a/src/first.zig b/src/first.zig").?;
    const trunc_pos = std.mem.find(u8, large_prompt, "\n[diff truncated]\n</workspace_diff>").?;
    const req_pos = std.mem.find(u8, large_prompt, "<original_request>\nRefactor module boundaries.\n</original_request>").?;
    try std.testing.expect(std.mem.find(u8, large_prompt, "<candidate_summary>") == null);
    try std.testing.expect(diff_start < header_pos);
    try std.testing.expect(header_pos < body_pos);
    try std.testing.expect(body_pos < trunc_pos);
    try std.testing.expect(trunc_pos < req_pos);
}
