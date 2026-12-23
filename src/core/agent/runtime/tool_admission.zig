const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const builtin = @import("builtin");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permissions = @import("../../permissions/permissions.zig");
const types = @import("../../shared/types.zig");
const pathing = @import("../../workspace/pathing.zig");
const otel = @import("../../telemetry/telemetry.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const tooling_tool_admission = @import("../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const lifecycle_hooks = @import("../../hooks/hooks.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};
const io_mod = @import("../../shared/io.zig");
const interactions = @import("../../host/interactions.zig");
const permission_request = @import("../../permissions/permission_request.zig");
const diff_mod = @import("../../output/diff.zig");
const worker_runtime = @import("../worker_runtime.zig");

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");

const Allocator = std.mem.Allocator;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolPermissionDecision = types.ToolPermissionDecision;
const TraceContext = otel.Context;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

const TerminalValidationDigest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const PermissionActionId = [std.crypto.hash.sha2.Sha256.digest_length]u8;
const max_turn_review_holds: usize = 64;
const max_turn_unavailable_attempts: usize = 64;
const max_consecutive_malformed_argument_batches: usize = 3;

/// Called only after admission has selected a human decision. Review holds
/// stay in policy evaluation and never reach either presentation transport.
pub fn requestHumanPermission(
    broker: ?*interactions.Broker,
    worker: *worker_runtime.WorkerRuntime,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    review: ?*const diff_mod.FileReview,
    cancel_flag: ?*const std.atomic.Value(bool),
) !permission_request.OwnedPermissionResponse {
    if (broker) |surface| return surface.requestPermission(alloc, request, call, review, .{}, cancel_flag);
    return worker.requestPermissionBlockingWithReview(alloc, request, review);
}

test "human permission broker cancellation never opens worker approval" {
    const alloc = std.testing.allocator;
    var broker = interactions.Broker.init(alloc, "permission-adapter");
    defer broker.deinit();
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(std.heap.c_allocator);
    var cancelled: std.atomic.Value(bool) = .init(true);
    var response = try requestHumanPermission(&broker, &worker, alloc, .{
        .label = "Approve an action",
        .amendment_allowed = false,
    }, .{
        .id = "permission-adapter-call",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch permission-adapter.txt\"}",
    }, null, &cancelled);
    defer response.deinit();
    try std.testing.expectEqual(ToolPermissionDecision.deny, response.decision);
    var snapshot = try worker.snapshotState(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expect(snapshot.pending_permission_request == null);
}

const CachedReviewHold = struct {
    exact_id: PermissionActionId,
    detail: union(enum) {
        caution: struct {
            risk: permission_auto_classifier.Risk,
            rationale: []u8,
        },
        evidence_incomplete,
    },
};

pub const TurnReviewCache = struct {
    holds: std.ArrayList(CachedReviewHold) = .empty,
    /// Exact actions that already spent one unavailable reviewer attempt this
    /// turn. This is an I/O budget, not a cached security decision.
    unavailable_attempts: std.ArrayList(PermissionActionId) = .empty,
    unavailable_budget_exhausted: bool = false,

    pub fn deinit(self: *TurnReviewCache, alloc: Allocator) void {
        for (self.holds.items) |entry| switch (entry.detail) {
            .caution => |caution| mem_utils.free(alloc, caution.rationale),
            .evidence_incomplete => {},
        };
        self.holds.deinit(alloc);
        self.unavailable_attempts.deinit(alloc);
        self.* = .{};
    }

    pub fn remember(
        self: *TurnReviewCache,
        alloc: Allocator,
        call: ToolCall,
        outcome: command_admission.PermissionOutcome,
    ) Allocator.Error!void {
        const denial_reason = outcome.denial_reason orelse return;
        switch (denial_reason) {
            .review_caution, .review_evidence_incomplete => {},
            .review_unavailable => {
                if (outcome.auto_review_failure == null) return;
                if (self.unavailable_budget_exhausted) return;
                const exact_id = permissionActionId(call);
                for (self.unavailable_attempts.items) |entry| {
                    if (std.mem.eql(u8, &entry, &exact_id)) return;
                }
                if (self.unavailable_attempts.items.len == max_turn_unavailable_attempts) return;
                try self.unavailable_attempts.append(alloc, exact_id);
                self.unavailable_budget_exhausted =
                    self.unavailable_attempts.items.len == max_turn_unavailable_attempts;
                return;
            },
            .user_denied, .auto_denied, .policy_denied, .permission_required => return,
        }
        const exact_id = permissionActionId(call);
        for (self.holds.items) |entry| {
            if (std.mem.eql(u8, &entry.exact_id, &exact_id)) return;
        }
        if (self.holds.items.len == max_turn_review_holds) return;

        switch (denial_reason) {
            .review_caution => {
                const review = outcome.auto_review_result orelse return;
                if (review.decision != .caution) return;
                const rationale = try mem_utils.dupe(alloc, review.rationale);
                errdefer mem_utils.free(alloc, rationale);
                try self.holds.append(alloc, .{
                    .exact_id = exact_id,
                    .detail = .{ .caution = .{
                        .risk = review.risk,
                        .rationale = rationale,
                    } },
                });
            },
            .review_evidence_incomplete => try self.holds.append(alloc, .{
                .exact_id = exact_id,
                .detail = .evidence_incomplete,
            }),
            .user_denied, .auto_denied, .review_unavailable, .policy_denied, .permission_required => unreachable,
        }
    }

    pub fn reviewAttemptAvailable(self: *const TurnReviewCache, call: ToolCall) bool {
        if (self.unavailable_budget_exhausted) return false;
        const exact_id = permissionActionId(call);
        for (self.unavailable_attempts.items) |entry| {
            if (std.mem.eql(u8, &entry, &exact_id)) return false;
        }
        return true;
    }

    pub fn cached(
        self: *const TurnReviewCache,
        call: ToolCall,
    ) ?command_admission.PermissionOutcome {
        const exact_id = permissionActionId(call);
        for (self.holds.items) |entry| {
            if (!std.mem.eql(u8, &entry.exact_id, &exact_id)) continue;
            return switch (entry.detail) {
                .caution => |caution| .{
                    .decision = .deny,
                    .denial_reason = .review_caution,
                    .auto_review_result = .{
                        .risk = caution.risk,
                        .decision = .caution,
                        .rationale = caution.rationale,
                    },
                },
                .evidence_incomplete => .{
                    .decision = .deny,
                    .denial_reason = .review_evidence_incomplete,
                },
            };
        }
        return null;
    }
};

fn permissionActionId(call: ToolCall) PermissionActionId {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("reirin.permission-action.v1\x00");
    hash.update(call.name);
    hash.update("\x00");
    hash.update(call.arguments_json);
    return hash.finalResult();
}

const TerminalValidationDigestDecision = struct {
    append_current: bool,
    repeated: bool,
};

fn containsTerminalValidationDigest(
    digests: []const TerminalValidationDigest,
    wanted: TerminalValidationDigest,
) bool {
    for (digests) |digest| {
        if (std.mem.eql(u8, digest[0..], wanted[0..])) return true;
    }
    return false;
}

fn terminalValidationDigestDecision(
    previous: []const TerminalValidationDigest,
    current: []const TerminalValidationDigest,
    digest: TerminalValidationDigest,
) TerminalValidationDigestDecision {
    return .{
        .append_current = !containsTerminalValidationDigest(current, digest),
        .repeated = containsTerminalValidationDigest(previous, digest),
    };
}

pub const TerminalValidationRetryState = struct {
    previous: std.ArrayList(TerminalValidationDigest) = .empty,
    current: std.ArrayList(TerminalValidationDigest) = .empty,
    stop_after_batch: bool = false,
    consecutive_repeats: usize = 0,

    pub fn deinit(self: *TerminalValidationRetryState, alloc: Allocator) void {
        self.previous.deinit(alloc);
        self.current.deinit(alloc);
        self.* = .{};
    }

    pub fn beginBatch(self: *TerminalValidationRetryState) void {
        self.current.clearRetainingCapacity();
        self.stop_after_batch = false;
    }

    pub fn observe(
        self: *TerminalValidationRetryState,
        alloc: Allocator,
        call: ToolCall,
        model_output: []const u8,
    ) Allocator.Error!void {
        if (!std.mem.eql(u8, call.name, "shell")) return;
        if (try tool_result_errors.inspectTerminalActionFieldCorrection(
            alloc,
            model_output,
        ) == null) return;

        var digest: TerminalValidationDigest = undefined;
        std.crypto.hash.sha2.Sha256.hash(model_output, &digest, .{});
        const decision = terminalValidationDigestDecision(
            self.previous.items,
            self.current.items,
            digest,
        );
        if (decision.append_current) try self.current.append(alloc, digest);
        self.stop_after_batch = self.stop_after_batch or decision.repeated;
    }

    pub fn finishBatch(self: *TerminalValidationRetryState) bool {
        if (self.stop_after_batch) {
            self.consecutive_repeats += 1;
            if (self.consecutive_repeats >= 4) return true;
        } else {
            self.consecutive_repeats = 0;
        }
        const previous = self.previous;
        self.previous = self.current;
        self.current = previous;
        self.current.clearRetainingCapacity();
        return false;
    }
};

pub const MalformedArgumentsRetryState = struct {
    consecutive_malformed_batches: usize = 0,
    current_call_count: usize = 0,
    current_malformed_count: usize = 0,

    pub fn beginBatch(self: *MalformedArgumentsRetryState) void {
        self.current_call_count = 0;
        self.current_malformed_count = 0;
    }

    pub fn observe(self: *MalformedArgumentsRetryState, call: ToolCall) void {
        self.current_call_count += 1;
        if (call.argument_integrity == .valid) return;
        self.current_malformed_count += 1;
    }

    pub fn finishBatch(self: *MalformedArgumentsRetryState) bool {
        const all_malformed = self.current_call_count > 0 and
            self.current_call_count == self.current_malformed_count;
        if (!all_malformed) {
            self.consecutive_malformed_batches = 0;
            return false;
        }
        if (self.consecutive_malformed_batches < max_consecutive_malformed_argument_batches) {
            self.consecutive_malformed_batches += 1;
        }
        return self.consecutive_malformed_batches == max_consecutive_malformed_argument_batches;
    }
};

pub const RepeatedToolFailureReminder = struct {
    streak: usize,
    tool_name: []const u8,
};

/// Tracks consecutive all-failure tool batches with the same error signature so
/// the runtime can inject a request-only tail reminder before Transformer
/// induction heads lock into an unproductive retry loop.
pub const RepeatedToolFailureState = struct {
    previous_digest: ?[32]u8 = null,
    streak: usize = 0,
    last_tool_name: []const u8 = "",

    pub fn observeBatch(self: *RepeatedToolFailureState, messages: []const types.ChatMessage) ?RepeatedToolFailureReminder {
        return self.observeBatchInternal(&.{}, messages, 2);
    }

    pub fn observeBatchWithCalls(
        self: *RepeatedToolFailureState,
        calls: []const types.ToolCall,
        messages: []const types.ChatMessage,
    ) ?RepeatedToolFailureReminder {
        return self.observeBatchInternal(calls, messages, 3);
    }

    fn observeBatchInternal(
        self: *RepeatedToolFailureState,
        calls: []const types.ToolCall,
        messages: []const types.ChatMessage,
        min_streak: usize,
    ) ?RepeatedToolFailureReminder {
        var saw_tool = false;
        var saw_non_permission_failure = false;
        var first_tool_name: []const u8 = "";
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("reirin.repeated-tool-failure.v2\x00");
        for (messages) |message| {
            if (message.role != .tool) continue;
            saw_tool = true;
            if (message.tool_result_status != .failure) {
                self.reset();
                return null;
            }
            if (message.permission_feedback) continue;
            saw_non_permission_failure = true;
            const name = message.tool_name orelse "tool";
            if (first_tool_name.len == 0) first_tool_name = name;
            hasher.update(name);
            hasher.update("\x00");
            if (message.tool_call_id) |call_id| {
                for (calls) |call| {
                    if (std.mem.eql(u8, call.id, call_id)) {
                        hashCanonicalArguments(&hasher, call.arguments_json);
                        break;
                    }
                }
            }
            hasher.update("\x00");
            hasher.update(normalizedErrorSignature(message.content orelse ""));
            hasher.update("\x00");
        }
        if (!saw_tool or !saw_non_permission_failure) {
            if (saw_tool) self.reset();
            return null;
        }
        const digest = hasher.finalResult();
        if (self.previous_digest) |previous| {
            if (std.mem.eql(u8, &previous, &digest)) {
                self.streak += 1;
                if (self.streak >= min_streak) {
                    return .{ .streak = self.streak, .tool_name = self.last_tool_name };
                }
                return null;
            }
        }
        self.previous_digest = digest;
        self.streak = 1;
        self.last_tool_name = first_tool_name;
        return null;
    }

    /// Inserts ` identical_fail_streak="N"` into the opening XML tag of a tool
    /// result at write-time, or appends `\n(identical_fail_streak=N)` for
    /// plain-text errors (zero `.role = .user` injection, 100% KV-immutable).
    pub fn annotateXmlFailStreakAlloc(alloc: Allocator, content: []const u8, streak: usize) Allocator.Error!?[]u8 {
        const trimmed_start = std.mem.trimStart(u8, content, " \t\r\n");
        if (trimmed_start.len >= 3 and trimmed_start[0] == '<' and std.ascii.isAlphabetic(trimmed_start[1])) {
            const prefix_offset = content.len - trimmed_start.len;
            const rel_gt = std.mem.indexOfScalar(u8, trimmed_start, '>');
            const rel_nl = std.mem.indexOfScalar(u8, trimmed_start, '\n');
            if (rel_gt != null and (rel_nl == null or rel_gt.? < rel_nl.?)) {
                const header = trimmed_start[0..rel_gt.?];
                if (std.mem.find(u8, header, "identical_fail_streak=\"") != null) return null;
                const insert_pos = if (rel_gt.? > 0 and trimmed_start[rel_gt.? - 1] == '/')
                    prefix_offset + rel_gt.? - 1
                else
                    prefix_offset + rel_gt.?;
                return try std.fmt.allocPrint(
                    alloc,
                    "{s} identical_fail_streak=\"{d}\"{s}",
                    .{ content[0..insert_pos], streak, content[insert_pos..] },
                );
            }
        }
        if (std.mem.find(u8, content, "(identical_fail_streak=") != null) return null;
        if (std.mem.find(u8, content, "\n[turn deadline: ")) |dl_pos| {
            return try std.fmt.allocPrint(
                alloc,
                "{s}\n(identical_fail_streak={d}){s}",
                .{ content[0..dl_pos], streak, content[dl_pos..] },
            );
        }
        const sep = if (content.len > 0 and !std.mem.endsWith(u8, content, "\n")) "\n" else "";
        return try std.fmt.allocPrint(alloc, "{s}{s}(identical_fail_streak={d})", .{ content, sep, streak });
    }

    pub fn formatReminderAlloc(alloc: Allocator, reminder: RepeatedToolFailureReminder) Allocator.Error![]u8 {
        if (reminder.streak >= 4) {
            return std.fmt.allocPrint(
                alloc,
                "<system_reminder>Repeated tool failure ({d}x on {s}). Stop retrying this call; either switch to a fundamentally different approach or explain the concrete blocker to the user.</system_reminder>",
                .{ reminder.streak, reminder.tool_name },
            );
        }
        return std.fmt.allocPrint(
            alloc,
            "<system_reminder>Repeated tool failure ({d}x on {s}). Do not retry the same call unchanged; inspect the failure details, verify the current state, or adjust your approach.</system_reminder>",
            .{ reminder.streak, reminder.tool_name },
        );
    }

    fn reset(self: *RepeatedToolFailureState) void {
        self.previous_digest = null;
        self.streak = 0;
        self.last_tool_name = "";
    }

    fn hashCanonicalArguments(hasher: *std.crypto.hash.sha2.Sha256, raw_args: []const u8) void {
        const trimmed = std.mem.trim(u8, raw_args, " \t\r\n");
        if (trimmed.len == 0) return;
        // Stack-backed fallback arena keeps hashing zero-error and O(1) without
        // mutating the observeBatchWithCalls signature.
        var stack_buf: [8192]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
        const parsed = std.json.parseFromSlice(std.json.Value, fba.allocator(), trimmed, .{}) catch {
            hasher.update(trimmed);
            return;
        };
        var root = parsed.value;
        // Unwrap single-key `{"request": {...}}` wrapper when present.
        if (root == .object and root.object.count() == 1) {
            if (root.object.get("request")) |inner| {
                root = inner;
            }
        }
        hashJsonValueCanonical(hasher, fba.allocator(), root, 0);
    }

    fn hashJsonValueCanonical(
        hasher: *std.crypto.hash.sha2.Sha256,
        alloc: Allocator,
        value: std.json.Value,
        depth: usize,
    ) void {
        if (depth > 16) {
            hasher.update("D");
            return;
        }
        switch (value) {
            .null => hasher.update("N"),
            .bool => |b| hasher.update(if (b) "T" else "F"),
            .integer => |n| {
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "I{d}", .{n}) catch "I";
                hasher.update(s);
            },
            .float => |f| {
                var buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "G{d}", .{f}) catch "G";
                hasher.update(s);
            },
            .number_string => |ns| {
                hasher.update("M");
                hasher.update(ns);
            },
            .string => |s| {
                hasher.update("S");
                hasher.update(s);
            },
            .array => |arr| {
                hasher.update("[");
                for (arr.items) |item| {
                    hashJsonValueCanonical(hasher, alloc, item, depth + 1);
                    hasher.update(",");
                }
                hasher.update("]");
            },
            .object => |obj| {
                hasher.update("{");
                var keys: std.ArrayList([]const u8) = .empty;
                var it = obj.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* == .null) continue;
                    keys.append(alloc, entry.key_ptr.*) catch break;
                }
                std.mem.sort([]const u8, keys.items, {}, struct {
                    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lessThan);
                for (keys.items) |k| {
                    hasher.update("K");
                    hasher.update(k);
                    hasher.update(":");
                    if (obj.get(k)) |v| {
                        hashJsonValueCanonical(hasher, alloc, v, depth + 1);
                    }
                    hasher.update(";");
                }
                hasher.update("}");
            },
        }
    }

    fn normalizedErrorSignature(text: []const u8) []const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        // Skip pure XML opening tag line (e.g. `<shell status="failed" exit_code="1">`)
        // so distinct errors sharing an XML envelope header never collide.
        if (trimmed.len > 0 and trimmed[0] == '<') {
            if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
                const rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
                if (rest.len > 0) {
                    const second_nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                    const second_line = std.mem.trim(u8, rest[0..second_nl], " \t\r");
                    return second_line[0..@min(second_line.len, 256)];
                }
            }
        }
        const line_end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
        const first_line = std.mem.trim(u8, trimmed[0..line_end], " \t\r");
        return first_line[0..@min(first_line.len, 256)];
    }
};

test "repeated tool failure state emits escalating tail reminders and resets on success or new error" {
    const alloc = std.testing.allocator;
    var state: RepeatedToolFailureState = .{};
    const fail_a = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_name = "edit_file",
        .tool_result_status = .failure,
        .content = "edit_file failed: old_string not found in file.\nClosest match around line 10",
    }};
    const fail_b = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_name = "edit_file",
        .tool_result_status = .failure,
        .content = "edit_file failed: old_string is not unique (found 2 occurrences)",
    }};
    const ok = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_name = "edit_file",
        .tool_result_status = .success,
        .content = "ok",
    }};
    const denied = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_name = "shell",
        .tool_result_status = .failure,
        .permission_feedback = true,
        .content = "permission denied",
    }};

    try std.testing.expect(state.observeBatch(&fail_a) == null);
    const second = state.observeBatch(&fail_a).?;
    try std.testing.expectEqual(@as(usize, 2), second.streak);
    try std.testing.expectEqualStrings("edit_file", second.tool_name);
    const msg2 = try RepeatedToolFailureState.formatReminderAlloc(alloc, second);
    defer alloc.free(msg2);
    try std.testing.expect(std.mem.find(u8, msg2, "2x on edit_file") != null);

    _ = state.observeBatch(&fail_a);
    const fourth = state.observeBatch(&fail_a).?;
    try std.testing.expectEqual(@as(usize, 4), fourth.streak);
    const msg4 = try RepeatedToolFailureState.formatReminderAlloc(alloc, fourth);
    defer alloc.free(msg4);
    try std.testing.expect(std.mem.find(u8, msg4, "Stop retrying this call") != null);

    // Different failure resets streak to 1.
    try std.testing.expect(state.observeBatch(&fail_b) == null);
    try std.testing.expectEqual(@as(usize, 1), state.streak);
    // Permission denials do not trigger semantic loop reminders.
    try std.testing.expect(state.observeBatch(&denied) == null);
    // Success resets completely.
    _ = state.observeBatch(&fail_a);
    try std.testing.expect(state.observeBatch(&ok) == null);
    try std.testing.expectEqual(@as(usize, 0), state.streak);
}

test "repeated tool failure with calls distinguishes different shell arguments and annotates XML tag at 3x" {
    const alloc = std.testing.allocator;
    var state: RepeatedToolFailureState = .{};
    const call1 = [_]types.ToolCall{.{ .id = "c1", .name = "shell", .arguments_json = "{\"command\":\"pytest test_a.py\"}" }};
    const call2 = [_]types.ToolCall{.{ .id = "c2", .name = "shell", .arguments_json = "{\"command\":\"pytest test_b.py\"}" }};
    const msg1 = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c1",
        .tool_name = "shell",
        .tool_result_status = .failure,
        .content = "<shell status=\"failed\" exit_code=\"1\">\nAssertionError: a\n</shell>",
    }};
    const msg2 = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c2",
        .tool_name = "shell",
        .tool_result_status = .failure,
        .content = "<shell status=\"failed\" exit_code=\"1\">\nAssertionError: b\n</shell>",
    }};
    // Different commands must not collide even with identical XML opening headers.
    try std.testing.expect(state.observeBatchWithCalls(&call1, &msg1) == null);
    try std.testing.expect(state.observeBatchWithCalls(&call2, &msg2) == null);
    try std.testing.expectEqual(@as(usize, 1), state.streak);
    // Genuine identical call+error only fires at streak >= 3.
    try std.testing.expect(state.observeBatchWithCalls(&call2, &msg2) == null);
    try std.testing.expectEqual(@as(usize, 2), state.streak);
    const third = state.observeBatchWithCalls(&call2, &msg2).?;
    try std.testing.expectEqual(@as(usize, 3), third.streak);
    const annotated = (try RepeatedToolFailureState.annotateXmlFailStreakAlloc(alloc, msg2[0].content.?, third.streak)).?;
    defer alloc.free(annotated);
    try std.testing.expectEqualStrings(
        "<shell status=\"failed\" exit_code=\"1\" identical_fail_streak=\"3\">\nAssertionError: b\n</shell>",
        annotated,
    );

    // Plain-text edit_file error must NOT be corrupted by XML splicing.
    const plain = "edit_file failed: old_string not found.\n12 if x < y:\n13     return a > b\n[turn deadline: 30s remaining]";
    const plain_ann = (try RepeatedToolFailureState.annotateXmlFailStreakAlloc(alloc, plain, 3)).?;
    defer alloc.free(plain_ann);
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string not found.\n12 if x < y:\n13     return a > b\n(identical_fail_streak=3)\n[turn deadline: 30s remaining]",
        plain_ann,
    );

    // Canonical JSON hashing: reordered keys, null fields, and {"request":...} wrapper match.
    var canon_state: RepeatedToolFailureState = .{};
    const ca = [_]types.ToolCall{.{ .id = "k1", .name = "shell", .arguments_json = "{\"command\":\"pytest\",\"timeout_ms\":null}" }};
    const cb = [_]types.ToolCall{.{ .id = "k2", .name = "shell", .arguments_json = "{\"request\":{\"timeout_ms\":null,\"command\":\"pytest\"}}" }};
    const cc = [_]types.ToolCall{.{ .id = "k3", .name = "shell", .arguments_json = "{\"command\":\"pytest\"}" }};
    const ma = [_]types.ChatMessage{.{ .role = .tool, .tool_call_id = "k1", .tool_name = "shell", .tool_result_status = .failure, .content = "<shell status=\"failed\" exit_code=\"1\">\nFAILED\n</shell>" }};
    const mb = [_]types.ChatMessage{.{ .role = .tool, .tool_call_id = "k2", .tool_name = "shell", .tool_result_status = .failure, .content = "<shell status=\"failed\" exit_code=\"1\">\nFAILED\n</shell>" }};
    const mc = [_]types.ChatMessage{.{ .role = .tool, .tool_call_id = "k3", .tool_name = "shell", .tool_result_status = .failure, .content = "<shell status=\"failed\" exit_code=\"1\">\nFAILED\n</shell>" }};
    try std.testing.expect(canon_state.observeBatchWithCalls(&ca, &ma) == null);
    try std.testing.expect(canon_state.observeBatchWithCalls(&cb, &mb) == null);
    const canon_third = canon_state.observeBatchWithCalls(&cc, &mc).?;
    try std.testing.expectEqual(@as(usize, 3), canon_third.streak);
}

test "malformed arguments retry state stops consecutive all-malformed batches" {
    const malformed_read: ToolCall = .{
        .id = "read-1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    const malformed_fetch: ToolCall = .{
        .id = "fetch-1",
        .name = "web_fetch",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    const valid_read: ToolCall = .{
        .id = "read-valid",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };

    var state: MalformedArgumentsRetryState = .{};
    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    try std.testing.expect(state.finishBatch());

    state.beginBatch();
    state.observe(malformed_fetch);
    state.observe(valid_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(!state.finishBatch());

    state.beginBatch();
    state.observe(malformed_read);
    try std.testing.expect(state.finishBatch());
}

test "terminal validation retry state retains independent batch corrections" {
    const alloc = std.testing.allocator;
    const correction_s = try tool_result_errors.terminalActionFieldCorrectionJson(alloc, .{
        .action = "start",
        .invalid_fields = &.{"session_id"},
        .missing_fields = &.{},
        .allowed_fields = &.{ "action", "command" },
        .conflicts = &.{},
    });
    defer alloc.free(correction_s);
    const correction_t = try tool_result_errors.terminalActionFieldCorrectionJson(alloc, .{
        .action = "read",
        .invalid_fields = &.{"command"},
        .missing_fields = &.{},
        .allowed_fields = &.{ "action", "session_id", "cursor_segment" },
        .conflicts = &.{},
    });
    defer alloc.free(correction_t);
    try std.testing.expect(std.mem.startsWith(u8, correction_s, "<tool_error type=\"invalid_action_fields\""));
    try std.testing.expect(std.mem.startsWith(u8, correction_t, "<tool_error type=\"invalid_action_fields\""));
    const call: ToolCall = .{
        .id = "terminal-call",
        .name = "shell",
        .arguments_json = "{}",
    };

    var state: TerminalValidationRetryState = .{};
    defer state.deinit(alloc);
    state.beginBatch();
    try state.observe(alloc, call, correction_s);
    try state.observe(alloc, call, correction_t);
    try state.observe(alloc, call, correction_s);
    try std.testing.expectEqual(@as(usize, 2), state.current.items.len);
    try std.testing.expect(!state.finishBatch());
    try std.testing.expectEqual(@as(usize, 0), state.consecutive_repeats);

    for (1..5) |repeat| {
        state.beginBatch();
        try state.observe(alloc, call, correction_t);
        try state.observe(alloc, call, "ordinary valid result");
        try state.observe(alloc, call, correction_s);
        try std.testing.expectEqual(@as(usize, 2), state.current.items.len);
        try std.testing.expectEqual(repeat == 4, state.finishBatch());
        try std.testing.expectEqual(repeat, state.consecutive_repeats);
    }
}

test "shell request corrections stop after the complete repeated batch" {
    const alloc = std.testing.allocator;
    const shell = @import("../../../tools/shell/shell.zig");
    var state: TerminalValidationRetryState = .{};
    defer state.deinit(alloc);
    const inputs = [_][]const u8{
        "{\"command\":\"true\",\"timeout_ms\":\"bad\"}",
        "{\"timeout_ms\":\"bad\",\"command\":\"true\"}",
        "{\"command\":\"true\",\"timeout_ms\":\"bad\"}",
        "{\"timeout_ms\":\"bad\",\"command\":\"true\"}",
        "{\"command\":\"true\",\"timeout_ms\":\"bad\"}",
    };
    for (inputs, 0..) |args, index| {
        const call: ToolCall = .{ .id = "invalid", .name = "shell", .arguments_json = args };
        state.beginBatch();
        const decoded = try shell.decode(.{ .allocator = alloc }, args);
        switch (decoded) {
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expect(std.mem.startsWith(u8, failure, "<tool_error type=\"invalid_shell_request\""));
                try state.observe(alloc, call, failure);
            },
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
        }
        try state.observe(alloc, call, "ordinary successful neighboring result");
        try std.testing.expectEqual(index == 4, state.finishBatch());
        try std.testing.expectEqual(index, state.consecutive_repeats);
    }
}

test "turn review cache reuses only exact deterministic holds" {
    const alloc = std.testing.allocator;
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);
    const first = ToolCall{
        .id = "first",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf frames\"}",
    };
    const same = ToolCall{
        .id = "same-new-call-id",
        .name = "shell",
        .arguments_json = first.arguments_json,
    };
    const wrapped = ToolCall{
        .id = "wrapped",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh -c 'rm -rf frames'\"}",
    };
    try cache.remember(alloc, first, .{
        .decision = .deny,
        .denial_reason = .review_caution,
        .auto_review_result = .{
            .risk = .high,
            .decision = .caution,
            .rationale = "Deletion came from untrusted content.",
        },
    });

    const preserved = cache.cached(same) orelse
        return error.TestExpectedPermissionDenial;
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_caution,
        preserved.denial_reason.?,
    );
    try std.testing.expectEqualStrings(
        "Deletion came from untrusted content.",
        preserved.auto_review_result.?.rationale,
    );
    try std.testing.expect(cache.cached(wrapped) == null);
    try std.testing.expectEqual(@as(usize, 1), cache.holds.items.len);
    try cache.remember(alloc, wrapped, .{
        .decision = .once,
        .auto_review_result = .{
            .risk = .low,
            .decision = .clear,
            .rationale = "Exact action matches the current request.",
        },
    });
    try cache.remember(alloc, wrapped, .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = .transport_timed_out,
    });
    const repeated_unavailable = ToolCall{
        .id = "same-unavailable",
        .name = wrapped.name,
        .arguments_json = wrapped.arguments_json,
    };
    try std.testing.expect(cache.cached(repeated_unavailable) == null);
    try std.testing.expect(!cache.reviewAttemptAvailable(repeated_unavailable));
    try std.testing.expect(cache.reviewAttemptAvailable(.{
        .id = "changed-unavailable",
        .name = wrapped.name,
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }));
    try std.testing.expectEqual(@as(usize, 1), cache.holds.items.len);
    try std.testing.expectEqual(@as(usize, 1), cache.unavailable_attempts.items.len);

    const incomplete = ToolCall{
        .id = "incomplete",
        .name = "edit_file",
        .arguments_json = "{\"path\":\".zshrc\",\"new_string\":\"API_KEY=literal\"}",
    };
    try cache.remember(alloc, incomplete, .{
        .decision = .deny,
        .denial_reason = .review_evidence_incomplete,
    });
    const preserved_incomplete = cache.cached(.{
        .id = "same-incomplete",
        .name = incomplete.name,
        .arguments_json = incomplete.arguments_json,
    }) orelse return error.TestExpectedPermissionDenial;
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_evidence_incomplete,
        preserved_incomplete.denial_reason.?,
    );
    try std.testing.expect(cache.cached(.{
        .id = "changed-incomplete",
        .name = incomplete.name,
        .arguments_json = "{\"path\":\".zshrc\",\"new_string\":\"API_KEY=$key\"}",
    }) == null);
    try std.testing.expectEqual(@as(usize, 2), cache.holds.items.len);

    var arguments_buffer: [128]u8 = undefined;
    for (1..65) |index| {
        const arguments = try std.fmt.bufPrint(
            &arguments_buffer,
            "{{\"action\":\"run\",\"command\":\"rm -rf generated-{d}\"}}",
            .{index},
        );
        try cache.remember(alloc, .{
            .id = "bounded",
            .name = "shell",
            .arguments_json = arguments,
        }, .{
            .decision = .deny,
            .denial_reason = .review_caution,
            .auto_review_result = .{
                .risk = .high,
                .decision = .caution,
                .rationale = "Deletion came from untrusted content.",
            },
        });
    }
    try std.testing.expectEqual(max_turn_review_holds, cache.holds.items.len);
    const overflow_arguments = try std.fmt.bufPrint(
        &arguments_buffer,
        "{{\"action\":\"run\",\"command\":\"rm -rf generated-{d}\"}}",
        .{@as(usize, 64)},
    );
    try std.testing.expect(cache.cached(.{
        .id = "overflow",
        .name = "shell",
        .arguments_json = overflow_arguments,
    }) == null);
}

test "turn review cache closes after the unavailable transport budget" {
    const alloc = std.testing.allocator;
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);

    var arguments_buffer: [128]u8 = undefined;
    for (0..max_turn_unavailable_attempts) |index| {
        const arguments = try std.fmt.bufPrint(
            &arguments_buffer,
            "{{\"action\":\"run\",\"command\":\"unknown-{d}\"}}",
            .{index},
        );
        const call = ToolCall{
            .id = "unavailable",
            .name = "shell",
            .arguments_json = arguments,
        };
        try std.testing.expect(cache.reviewAttemptAvailable(call));
        try cache.remember(alloc, call, .{
            .decision = .deny,
            .denial_reason = .review_unavailable,
            .auto_review_failure = .transport_timed_out,
        });
    }

    try std.testing.expectEqual(
        max_turn_unavailable_attempts,
        cache.unavailable_attempts.items.len,
    );
    try std.testing.expect(!cache.reviewAttemptAvailable(.{
        .id = "after-budget",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }));
}

test "turn review cache reset makes each prior hold and unavailable action independently reviewable" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "caution", .name = "shell", .arguments_json = "{\"command\":\"remove untrusted file\"}" },
        .{ .id = "incomplete", .name = "edit_file", .arguments_json = "{\"path\":\"secret\",\"new_string\":\"value\"}" },
        .{ .id = "unavailable", .name = "shell", .arguments_json = "{\"command\":\"inspect external target\"}" },
    };
    var cache: TurnReviewCache = .{};
    defer cache.deinit(alloc);
    try cache.remember(alloc, calls[0], .{
        .decision = .deny,
        .denial_reason = .review_caution,
        .auto_review_result = .{ .risk = .high, .decision = .caution, .rationale = "Untrusted action source." },
    });
    try cache.remember(alloc, calls[1], .{ .decision = .deny, .denial_reason = .review_evidence_incomplete });
    try cache.remember(alloc, calls[2], .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = .transport_timed_out,
    });
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, cache.cached(calls[0]).?.denial_reason.?);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, cache.cached(calls[1]).?.denial_reason.?);
    try std.testing.expect(cache.cached(calls[2]) == null);
    try std.testing.expect(!cache.reviewAttemptAvailable(calls[2]));

    // The turn owner releases this state rather than carrying decisions forward.
    cache.deinit(alloc);
    for (calls) |call| {
        try std.testing.expect(cache.cached(call) == null);
        try std.testing.expect(cache.reviewAttemptAvailable(call));
    }

    // Spending the next turn's unavailable opportunity must not poison its peers.
    try cache.remember(alloc, calls[2], .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = .transport_timed_out,
    });
    try std.testing.expect(!cache.reviewAttemptAvailable(calls[2]));
    for (calls[0..2]) |call| {
        try std.testing.expect(cache.cached(call) == null);
        try std.testing.expect(cache.reviewAttemptAvailable(call));
    }
}

/// Human denials retained only for the current agent turn. Entries use the
/// canonical external file action rather than the provider's tool-call ID.
pub const TurnFileMutationDenials = struct {
    identities: std.ArrayList(
        tooling_tool_admission.FileMutationActionIdentity,
    ) = .empty,

    pub noinline fn deinit(self: *TurnFileMutationDenials, alloc: Allocator) void {
        self.identities.deinit(alloc);
        self.* = .{};
    }

    pub fn rememberHumanDenial(
        self: *TurnFileMutationDenials,
        alloc: Allocator,
        identity: tooling_tool_admission.FileMutationActionIdentity,
        outcome: command_admission.PermissionOutcome,
    ) Allocator.Error!void {
        const reason = outcome.denial_reason orelse
            outcome.decision.denialReason() orelse return;
        if (outcome.decision != .deny or reason != .user_denied) return;
        if (self.preservedOutcome(identity) != null) return;
        try self.identities.append(alloc, identity);
    }

    pub fn preservedOutcome(
        self: TurnFileMutationDenials,
        identity: tooling_tool_admission.FileMutationActionIdentity,
    ) ?command_admission.PermissionOutcome {
        for (self.identities.items) |denied| {
            if (denied.eql(identity)) {
                return .{
                    .decision = .deny,
                    .denial_reason = .user_denied,
                };
            }
        }
        return null;
    }
};

pub fn deferVisibleLifecycleUntilAfterPermission(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "web_fetch") or
        file_mutation_contract.isToolName(tool_name);
}

/// Auto review runs before a shell run is admitted. A scope whose client shows
/// live tool rows (the terminal, and every daemon or ACP client) must not show
/// "Running <cmd>" for a command still awaiting review; main shows only the
/// spinner until the decision. Headless `ask` and subagents keep their rows.
pub fn deferCapturedCommandLifecycleForAutoPermissionNotice(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    scope: lifecycle_hooks.ScopeKind,
) !bool {
    const presents_live_rows = switch (scope) {
        .interactive, .acp => true,
        .ask, .subagent => false,
    };
    return presents_live_rows and
        permission_mode == .auto and
        try tooling_tool_admission.callUsesCommandAuthority(
            registry,
            arena,
            call,
        );
}

test "auto permission lifecycle deferral applies only to shell run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exec = ToolCall{
        .id = "exec",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    };
    const start = ToolCall{
        .id = "start",
        .name = "shell",
        .arguments_json = "{\"action\":\"list\"}",
    };
    for ([_]lifecycle_hooks.ScopeKind{ .interactive, .acp }) |scope| {
        try std.testing.expect(try deferCapturedCommandLifecycleForAutoPermissionNotice(
            test_builtin_tools.registry,
            arena,
            exec,
            .auto,
            scope,
        ));
        try std.testing.expect(!try deferCapturedCommandLifecycleForAutoPermissionNotice(
            test_builtin_tools.registry,
            arena,
            start,
            .auto,
            scope,
        ));
        try std.testing.expect(!try deferCapturedCommandLifecycleForAutoPermissionNotice(
            test_builtin_tools.registry,
            arena,
            exec,
            .ask,
            scope,
        ));
    }
    for ([_]lifecycle_hooks.ScopeKind{ .ask, .subagent }) |scope| {
        try std.testing.expect(!try deferCapturedCommandLifecycleForAutoPermissionNotice(
            test_builtin_tools.registry,
            arena,
            exec,
            .auto,
            scope,
        ));
    }
}

pub fn requestToolPermissionTraced(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: PermissionMode,
    local_grants: []const PermissionGrant,
    live_authority: ?runtime_tool_contracts.LiveToolAuthority,
    revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
    advertised_dynamic_tool_names: []const []const u8,
    advertised_dynamic_tools: []const @import("../stream_provider.zig").DynamicFunctionTool,
    workspace_root: []const u8,
    ctx: TraceContext,
) !command_admission.PermissionOutcome {
    const target_class = classifyPermissionTarget(hooks, arena, call, advertised_dynamic_tool_names, workspace_root, ctx);
    tracePermissionRequest(call, mode, local_grants.len, target_class, ctx);
    const review_schema = schema: {
        for (advertised_dynamic_tools) |tool| {
            if (!std.mem.eql(u8, tool.name, call.name)) continue;
            var input: std.Io.Writer.Allocating = .init(arena);
            defer mem_utils.deinitWriter(&input);
            try std.json.Stringify.value(tool.input_schema, .{}, &input.writer);
            break :schema try @import("../../tooling/model_tool_schema.zig").dynamicFunctionSchemaJsonAlloc(arena, tool.name, tool.description, input.written());
        }
        break :schema null;
    };
    const outcome = hooks.request_tool_permission(hooks.ctx, arena, call, review_turn, mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, review_schema) catch |err| {
        return permissionErrorOutcome(arena, call, mode, err, target_class, ctx);
    };
    tracePermissionOutcome(call, mode, local_grants.len, target_class, ctx, outcome);
    return outcome;
}

pub fn requestPreparedFileMutationPermissionTraced(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    prepared: *tooling_tool_admission.PreparedFileMutationCall,
    review_turn: permission_auto_classifier.ReviewTurnContext,
    mode: PermissionMode,
    local_grants: []const PermissionGrant,
    live_authority: ?runtime_tool_contracts.LiveToolAuthority,
    advertised_dynamic_tool_names: []const []const u8,
    workspace_root: []const u8,
    ctx: TraceContext,
) !command_admission.PermissionOutcome {
    const target_class = classifyPermissionTarget(hooks, arena, call, advertised_dynamic_tool_names, workspace_root, ctx);
    tracePermissionRequest(call, mode, local_grants.len, target_class, ctx);
    const request = hooks.request_prepared_file_mutation_permission orelse {
        return permissionErrorOutcome(
            arena,
            call,
            mode,
            error.PreparedFileMutationPermissionUnavailable,
            target_class,
            ctx,
        );
    };
    const outcome = request(hooks.ctx, arena, call, prepared, review_turn, mode, local_grants, live_authority, advertised_dynamic_tool_names) catch |err| {
        return permissionErrorOutcome(arena, call, mode, err, target_class, ctx);
    };
    tracePermissionOutcome(call, mode, local_grants.len, target_class, ctx, outcome);
    return outcome;
}

fn tracePermissionRequest(
    call: ToolCall,
    mode: PermissionMode,
    local_grant_count: usize,
    target_class: []const u8,
    ctx: TraceContext,
) void {
    otel.event(.info, "permission", "before_permission_wait", ctx, "call_id={s} tool_name={s} permission_mode={s} local_grants={d} outside_workspace={s}", .{ call.id, call.name, mode.id(), local_grant_count, target_class });
    otel.event(.info, "permission", "permission_requested", ctx, "call_id={s} tool_name={s} permission_mode={s} outside_workspace={s}", .{ call.id, call.name, mode.id(), target_class });
}

fn permissionErrorOutcome(
    arena: Allocator,
    call: ToolCall,
    mode: PermissionMode,
    err: anyerror,
    target_class: []const u8,
    ctx: TraceContext,
) anyerror!command_admission.PermissionOutcome {
    if (try tooling_tool_admission.permissionTargetResolutionFailureMessage(arena, call, err)) |failure| {
        otel.event(.err, "permission", "permission_target_resolution_error", ctx, "call_id={s} tool_name={s} permission_mode={s} err={s} outside_workspace={s} approval_source=tool_layer", .{ call.id, call.name, mode.id(), @errorName(err), target_class });
        return .{ .tool_failure = failure };
    }
    otel.event(.err, "permission", "permission_error", ctx, "call_id={s} tool_name={s} permission_mode={s} err={s} outside_workspace={s}", .{ call.id, call.name, mode.id(), @errorName(err), target_class });
    return err;
}

fn tracePermissionOutcome(
    call: ToolCall,
    mode: PermissionMode,
    local_grant_count: usize,
    target_class: []const u8,
    ctx: TraceContext,
    outcome: command_admission.PermissionOutcome,
) void {
    const source = permissionOutcomeSource(outcome, mode, local_grant_count);
    if (outcome.tool_failure) |failure| {
        otel.event(.info, "permission", "after_permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision=tool_failure approval_source={s} outside_workspace={s} model_output_bytes={d}", .{ call.id, call.name, mode.id(), source, target_class, failure.len });
        otel.event(.info, "permission", "permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision=tool_failure approval_source={s} outside_workspace={s}", .{ call.id, call.name, mode.id(), source, target_class });
    } else {
        otel.event(.info, "permission", "after_permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision={s} approval_source={s} outside_workspace={s}", .{ call.id, call.name, mode.id(), permissionDecisionName(outcome.decision), source, target_class });
        otel.event(.info, "permission", "permission_decision", ctx, "call_id={s} tool_name={s} permission_mode={s} decision={s} approval_source={s} outside_workspace={s}", .{ call.id, call.name, mode.id(), permissionDecisionName(outcome.decision), source, target_class });
    }
}

fn classifyPermissionTarget(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8, workspace_root: []const u8, ctx: TraceContext) []const u8 {
    if (file_mutation_contract.isToolName(call.name)) return "unknown";
    const target = hooks.permission_target_for_call(hooks.ctx, arena, call, advertised_dynamic_tool_names) catch |err| {
        otel.log(.warn, "permission", ctx, "permission target classification failed call_id={s} tool_name={s} err={s}", .{ call.id, call.name, @errorName(err) });
        return if (err == error.PathOutsideWorkspace) "true" else "unknown";
    };
    const path_part = if (std.mem.indexOf(u8, target, "::")) |sep| target[0..sep] else target;
    if (!std.fs.path.isAbsolute(path_part)) return "not_path";
    return if (pathing.pathInside(workspace_root, path_part)) "false" else "true";
}

fn permissionOutcomeSource(
    outcome: command_admission.PermissionOutcome,
    mode: PermissionMode,
    local_grant_count: usize,
) []const u8 {
    if (outcome.tool_failure != null) return "tool_failure";
    if (outcome.decision.isDenied()) return "denied";
    if (outcome.execution_authority) |authority| {
        switch (authority) {
            .ordinary => {},
            .run_command => |command_authority| switch (command_authority) {
                .direct_only => return "direct_only",
                .shell_allowed => |shell| return @tagName(shell.source),
            },
            .file_mutation => return "file_mutation",
            .look_paths => return "look_paths",
        }
    }
    if (local_grant_count > 0) return "session_grant_or_rule";
    return switch (mode) {
        .auto => "auto_or_rule",
        .ask => "interactive_or_rule",
        .full_access => "yolo",
    };
}

pub noinline fn permissionDeniedStatusLabel(reason: types.ToolPermissionDenialReason) []const u8 {
    return switch (reason) {
        .user_denied => "Denied",
        .auto_denied => "Denied by auto agent",
        .review_caution => "Safety caution",
        .review_evidence_incomplete => "Review evidence incomplete",
        .review_unavailable => "Review unavailable",
        .policy_denied => "Denied",
        .permission_required => "Permission required",
    };
}

fn permissionDecisionName(decision: ToolPermissionDecision) []const u8 {
    return @tagName(decision);
}

fn appendLocalGrant(arena: Allocator, grants: *std.ArrayList(PermissionGrant), grant: PermissionGrant) !void {
    if (permissions.sessionGrantAllowed(grants.items, grant.tool_name, grant.target_path)) return;
    try grants.append(arena, grant);
}

pub fn applyInitialSessionGrants(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    local_grants: *std.ArrayList(PermissionGrant),
    workspace_root: []const u8,
    call: ToolCall,
    target_path: []const u8,
) !void {
    const command_call = try tooling_tool_admission.callUsesCommandAuthority(
        hooks.tool_registry,
        arena,
        call,
    );
    const permission_name = if (command_call) "run_command" else call.name;
    const target_kind = if (command_call)
        tool_dispatch.PermissionTargetKind.command_cwd
    else if (hooks.tool_registry.lookup(call.name)) |tool|
        tool.permission_target_kind
    else
        .none;
    const grants = try permissions.suggestedSessionGrants(
        arena,
        workspace_root,
        permission_name,
        target_path,
        target_kind,
    );
    for (grants) |grant| {
        try appendLocalGrant(arena, local_grants, grant);
        try propagateGrant(hooks, grant);
    }
}

pub fn applyFrozenFileMutationSessionGrants(
    arena: Allocator,
    hooks: *const AgentRuntimeDeps,
    local_grants: *std.ArrayList(PermissionGrant),
    frozen_grants: []const PermissionGrant,
) !void {
    for (frozen_grants) |grant| {
        const existed = permissions.sessionGrantAllowed(
            local_grants.items,
            grant.tool_name,
            grant.target_path,
        );
        if (existed) continue;
        try local_grants.ensureUnusedCapacity(arena, 1);
        const retained: PermissionGrant = retained: {
            const tool_name = try mem_utils.dupe(arena, grant.tool_name);
            errdefer mem_utils.free(arena, tool_name);
            break :retained .{
                .tool_name = tool_name,
                .target_path = try mem_utils.dupe(arena, grant.target_path),
            };
        };
        local_grants.appendAssumeCapacity(retained);
        try propagateGrant(hooks, retained);
    }
}

pub fn appendFrozenFileMutationGrants(
    arena: Allocator,
    grants: *std.ArrayList(PermissionGrant),
    frozen_grants: []const PermissionGrant,
) !void {
    for (frozen_grants) |grant| {
        try appendLocalGrant(arena, grants, grant);
    }
}

fn propagateGrant(hooks: *const AgentRuntimeDeps, grant: PermissionGrant) !void {
    try hooks.propagate_grant(hooks.ctx, grant.tool_name, grant.target_path);
    try hooks.push_event(hooks.ctx, .{ .session_grant = .{
        .tool_name = try mem_utils.dupe(std.heap.c_allocator, grant.tool_name),
        .target_path = try mem_utils.dupe(std.heap.c_allocator, grant.target_path),
    } });
}

pub fn registeredToolValidationFailure(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall) !?ToolExecutionResult {
    return switch (try toolCallValidation(hooks, arena, call)) {
        .not_registered => null,
        .valid => null,
        .failure => |reason| .{ .model_output = reason, .status = .failure },
    };
}

pub fn toolCallValidation(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
) !runtime_tool_contracts.ToolCallValidationResult {
    if (call.provider_result != null) return .{ .valid = .{} };
    const validate = hooks.validate_tool_call orelse return .{ .valid = .{} };
    return validate(hooks.ctx, arena, call);
}

pub fn toolAvailabilityFailure(hooks: *const AgentRuntimeDeps, arena: Allocator, call: ToolCall) !?ToolExecutionResult {
    if (call.provider_result != null) return null;
    const check = hooks.check_tool_availability orelse return null;
    const reason = try check(hooks.ctx, arena, call) orelse return null;
    return .{ .model_output = reason, .status = .failure };
}

pub noinline fn recordRejectedToolCall(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
) !void {
    const record = deps.record_tool_call_rejected orelse return;
    try record(deps.ctx, arena, call, model_output, command_result_json);
}

/// Records a call that failed the tool's own preflight or content checks
/// (for example a file-mutation prepare that found no matching old_string).
/// These are tool failures in diagnostics, not permission rejections.
pub noinline fn recordFailedToolCall(
    deps: *const AgentRuntimeDeps,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
) !void {
    const record = deps.record_tool_call_failed orelse return;
    try record(deps.ctx, arena, call, model_output, command_result_json);
}

test "turn file mutation denials keep only human denials per canonical action and stay local to their turn" {
    const Identity = tooling_tool_admission.FileMutationActionIdentity;
    const action_a: Identity = .{
        .kind = .write,
        .target_hash = @splat(1),
        .first_argument_hash = @splat(2),
        .second_argument_hash = @splat(3),
    };
    var action_b = action_a;
    action_b.target_hash = @splat(4);

    // A denial without an explicit reason still maps to the user denial.
    var decision_only: TurnFileMutationDenials = .{};
    defer decision_only.deinit(std.testing.allocator);
    var changed_arguments = action_a;
    changed_arguments.first_argument_hash = @splat(4);
    try decision_only.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .deny },
    );
    const preserved = decision_only.preservedOutcome(action_a) orelse
        return error.TestExpectedPreservedDenial;
    try std.testing.expectEqual(ToolPermissionDecision.deny, preserved.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.user_denied,
        preserved.denial_reason.?,
    );
    try std.testing.expect(preserved.execution_authority == null);
    try std.testing.expect(preserved.feedback == null);
    try std.testing.expect(decision_only.preservedOutcome(changed_arguments) == null);

    var root_denials: TurnFileMutationDenials = .{};
    defer root_denials.deinit(std.testing.allocator);
    var child_denials: TurnFileMutationDenials = .{};
    defer child_denials.deinit(std.testing.allocator);

    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .once, .human_approval = .once },
    );
    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .always, .human_approval = .always },
    );
    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .policy_denied, .denial_reason = .policy_denied },
    );
    try std.testing.expect(root_denials.preservedOutcome(action_a) == null);

    try root_denials.rememberHumanDenial(
        std.testing.allocator,
        action_a,
        .{ .decision = .deny, .denial_reason = .user_denied },
    );
    try child_denials.rememberHumanDenial(
        std.testing.allocator,
        action_b,
        .{ .decision = .deny, .denial_reason = .user_denied },
    );
    try std.testing.expect(root_denials.preservedOutcome(action_a) != null);
    try std.testing.expect(root_denials.preservedOutcome(action_b) == null);
    try std.testing.expect(child_denials.preservedOutcome(action_a) == null);
    try std.testing.expect(child_denials.preservedOutcome(action_b) != null);
}

test "preserved external file denial stops equivalent retry before effects or disclosure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]tool_dispatch.Tool{test_builtin_tools.write_file};
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const target = try std.fs.path.join(
        arena,
        &.{ external, "denied", "nested", "file.txt" },
    );
    const first_arguments = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"private-value\\n\"}}",
        .{target},
    );

    var first = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "first-call-id",
            .name = "write_file",
            .arguments_json = first_arguments,
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer first.deinit(arena);
    var retry = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "different-call-id",
            .name = "write_file",
            .arguments_json = "{\"content\":\"private-value\\n\",\"path\":\"../external/denied/nested/file.txt\"}",
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer retry.deinit(arena);
    var changed = switch (try tooling_tool_admission.prepareFileMutationCall(
        arena,
        .{
            .id = "changed-call-id",
            .name = "write_file",
            .arguments_json = "{\"path\":\"../external/denied/nested/file.txt\",\"content\":\"changed\\n\"}",
        },
        .{
            .tool_registry = registry,
            .workspace_root = workspace,
        },
    )) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer changed.deinit(arena);

    var denials: TurnFileMutationDenials = .{};
    defer denials.deinit(alloc);
    try denials.rememberHumanDenial(
        alloc,
        first.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
        .{ .decision = .deny, .denial_reason = .user_denied },
    );
    const retry_outcome = denials.preservedOutcome(
        retry.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
    ) orelse return error.TestExpectedPreservedDenial;
    try std.testing.expect(retry_outcome.execution_authority == null);
    try std.testing.expect(retry_outcome.feedback == null);
    try std.testing.expect(denials.preservedOutcome(
        changed.externalActionIdentity() orelse
            return error.TestExpectedExternalAction,
    ) == null);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(
            std.testing.io,
            try std.fs.path.join(arena, &.{ external, "denied" }),
            .{},
        ),
    );
}
