//! Product regressions formerly owned by the terminal App. These exercise the
//! session-owned root service directly; no terminal facade participates.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const session = @import("../session/session.zig");
const session_host = @import("session_host.zig");
const background = @import("background.zig");
const coordinator = @import("../agent/root_turn_coordinator.zig");
const worker = @import("../agent/worker_runtime.zig");
const codec = @import("../session/session_codec.zig");
const localized_text = @import("../i18n/localized_text.zig");
const Allocator = std.mem.Allocator;
const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

fn canonicalState() session_host.State {
    return .{
        .session_id = @constCast("product-parity"),
        .model = @constCast("local/test-model"),
        .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"),
        .mode = "code",
        .workspace_root = "/workspace",
        .api_key = "private-key",
        .agent_step_limit = 8,
        .max_tool_result_bytes = 4096,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
}

fn rootRuntime(alloc: Allocator, state: *session_host.State, writable: ?*@import("../session/session_store.zig").LoadedWritableSession) !background.Runtime {
    return background.Runtime.init(alloc, .{
        .session_id = state.session_id,
        .session = &state.session_rt,
        .writable = writable,
        .write_mutex = &state.session_write_mutex,
    });
}

/// Only the executing boundary is controlled. Root admission, persistence,
/// history, cancellation and worker output remain the real service.
const ExecutionGate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    outcome: coordinator.State = .completed,
    failure: ?anyerror = null,
    destroyed: bool = false,

    fn run(raw: *anyopaque, root: *background.Root) !background.Result {
        const self: *ExecutionGate = @ptrCast(@alignCast(raw));
        self.entered.set(io.getIo());
        try self.release.waitTimeout(io.getIo(), timeout);
        if (self.failure) |err| return err;
        return .{ .outcome = if (root.state.cancel_flag.load(.acquire)) .cancelled else self.outcome, .reply = "settled" };
    }

    fn destroy(raw: *anyopaque) void {
        const self: *ExecutionGate = @ptrCast(@alignCast(raw));
        self.destroyed = true;
    }

    fn start(self: *ExecutionGate, runtime: *background.Runtime, root: *background.Root) !void {
        runtime.start(root, self, run, destroy) catch |err| {
            runtime.discard(root);
            return err;
        };
        try self.entered.waitTimeout(io.getIo(), timeout);
    }
};

fn checkpoint(root: *background.Root, prompt: []const u8) codec.RecoveryCheckpoint {
    return .{
        .turn_id = root.owner.id,
        .user = .{ .text = @constCast(prompt) },
        .assistant_source = @constCast("partial answer"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test-model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 4,
        .consumed_provider_attempts = 1,
    };
}

const DurableSession = struct {
    home: @import("../shared/test_env.zig").LeaseHome,
    store: @import("../session/session_store.zig").Store,
    writable: @import("../session/session_store.zig").LoadedWritableSession,

    fn init(self: *DurableSession, alloc: Allocator) !void {
        try self.home.install(alloc);
        errdefer self.home.deinit(alloc);
        self.store = try @import("../session/session_store.zig").Store.initFromHome(alloc, self.home.home, self.home.root);
        errdefer self.store.deinit(alloc);
        const state: codec.DurableSessionState = .{
            .id = @constCast("product-parity"),
            .origin_workspace_root = @constCast(self.home.root),
            .workspace_root = @constCast(self.home.root),
            .created_at_ms = 10,
            .updated_at_ms = 10,
            .conversation_language = session.ConversationLanguage.literal("en"),
            .preferences = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        };
        self.writable = try self.store.startWritableSession(alloc, state);
    }

    fn seedHistory(self: *DurableSession, alloc: Allocator, canonical: *session_host.State, prompt: []const u8, reply: []const u8) !void {
        const turn = try session.makeAssistantTurn(alloc, prompt, reply);
        defer types.freeHistoryTurn(alloc, turn);
        _ = try self.writable.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = canonical.session_rt.languageSnapshot(), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 11);
        try canonical.session_rt.appendHistoryEntry(alloc, turn);
    }

    /// `writable.state.history` is only the one-time resume projection; commits
    /// never extend it, so durable evidence is read back from the session log.
    fn durableHistory(self: *DurableSession, alloc: Allocator) !@import("../session/session_store.zig").HistoryPage {
        return self.store.loadHistoryPage(alloc, self.writable.active_id, null, 100);
    }

    fn deinit(self: *DurableSession, alloc: Allocator) void {
        self.writable.deinit(alloc);
        self.store.deinit(alloc);
        self.home.deinit(alloc);
    }
};

test "host root preparation allocation failure retains canonical history images context and idle reminders" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const owner_alloc = std.testing.allocator;
            var canonical = canonicalState();
            defer canonical.session_rt.deinit(owner_alloc);
            var original = try session.makeAssistantTurn(owner_alloc, "pinned request", "pinned answer");
            defer types.freeHistoryTurn(owner_alloc, original);
            original.assistant.user.runtime_context = try owner_alloc.dupe(u8, "pinned runtime context");
            original.assistant.user.images = try types.dupeImageAttachmentSlice(owner_alloc, &.{.{ .path = @constCast("pinned.png"), .media_type = @constCast("image/png"), .inline_data = @constCast("pinned image bytes") }});
            try canonical.session_rt.appendHistoryEntry(owner_alloc, original);
            _ = try canonical.session_rt.agent.recordHostReminder(.setting_change, "idle change", "setting:idle");
            var runtime = try rootRuntime(alloc, &canonical, null);
            defer runtime.deinit();
            const root = runtime.prepare(.{ .request = "request", .base_state = &canonical }) catch |err| {
                const retained = canonical.session_rt.agent.history.items[0].assistant;
                try std.testing.expectEqualStrings("pinned request", retained.user.text);
                try std.testing.expectEqualStrings("pinned image bytes", retained.user.images[0].inline_data.?);
                try std.testing.expectEqualStrings("pinned runtime context", retained.user.runtime_context.?);
                try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
                return err;
            };
            defer runtime.discard(root);
            try std.testing.expect(root.base.history.ptr != canonical.session_rt.agent.history.items.ptr);
            try std.testing.expectEqualStrings("pinned answer", root.base.history[0].assistant.assistant);
            try std.testing.expectEqualStrings("pinned image bytes", root.state.session_rt.agent.history.items[0].assistant.user.images[0].inline_data.?);
            try std.testing.expectEqualStrings("pinned runtime context", root.state.session_rt.agent.history.items[0].assistant.user.runtime_context.?);
            try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "host roots own frozen admission credentials settings grants history and cancellation" {
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    try canonical.session_rt.appendAssistantHistoryTurn(alloc, "before", "committed");
    try canonical.retainGrant(alloc, "run_command", "git status");
    defer types.freePermissionGrantSlice(alloc, canonical.session_grants);
    var key = "private-key".*;
    canonical.api_key = &key;
    canonical.fast_mode = true;
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    const first = try runtime.prepare(.{ .request = "first", .base_state = &canonical });
    defer runtime.discard(first);
    canonical.fast_mode = false;
    canonical.agent_step_limit = 3;
    const second = try runtime.prepare(.{ .request = "second", .base_state = &canonical });
    defer runtime.discard(second);
    key[0] = 'X';
    canonical.session_rt.agent.history.items[0].assistant.user.text[0] = 'X';
    first.state.cancel_flag.store(true, .release);
    try first.state.session_rt.appendAssistantHistoryTurn(alloc, "first only", "private partial");
    try std.testing.expectEqualStrings("private-key", first.state.api_key);
    try std.testing.expectEqualStrings("before", first.base.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("before", second.state.session_rt.agent.history.items[0].assistant.user.text);
    try std.testing.expect(first.state.fast_mode);
    try std.testing.expect(!second.state.fast_mode);
    try std.testing.expectEqual(@as(usize, 8), first.state.agent_step_limit);
    try std.testing.expectEqual(@as(usize, 3), second.state.agent_step_limit);
    try std.testing.expect(!second.state.cancel_flag.load(.acquire));
    try std.testing.expect(first.owner != second.owner);
    try std.testing.expect(first.state.session_grants.ptr != canonical.session_grants.ptr);
    try std.testing.expectEqualStrings("git status", first.state.session_grants[0].target_path);
    try std.testing.expectEqual(@as(usize, 1), second.state.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.history.items.len);
}

test "host queued followups see owned results and compaction while admission remains pinned" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |compact| {
        var canonical = canonicalState();
        defer canonical.session_rt.deinit(alloc);
        try canonical.session_rt.appendAssistantHistoryTurn(alloc, "old request", "PINNED_PREFIX");
        var runtime = try rootRuntime(alloc, &canonical, null);
        defer runtime.deinit();
        var gate: ExecutionGate = .{};
        defer gate.release.set(io.getIo());
        const root = try runtime.prepare(.{ .request = "first request", .base_state = &canonical });
        try gate.start(&runtime, root);
        try runtime.enqueueFollowUp(.{ .blocks = "second request" });
        try std.testing.expect((try runtime.takeFollowUp(alloc)) == null);
        if (compact) try root.commitCompaction(.{
            .summary = @constCast(types.context_handoff_open ++ "\nCOMPACTED_PREFIX\n" ++ types.context_handoff_close),
            .removed_turn_count = 1,
            .compaction_count = 1,
        }, null, .{ .turns = 1 });
        const turn = try session.makeAssistantTurn(alloc, "first request", "FIRST_OWNED_REPLY");
        defer types.freeHistoryTurn(alloc, turn);
        try root.appendHistoryTurn(turn);
        try std.testing.expectEqualStrings("FIRST_OWNED_REPLY", root.state.session_rt.agent.history.items[1].assistant.assistant);
        try std.testing.expectEqualStrings("PINNED_PREFIX", root.base.history[0].assistant.assistant);
        gate.release.set(io.getIo());
        runtime.join();
        var queued = (try runtime.takeFollowUp(alloc)).?;
        defer queued.deinit(alloc);
        try std.testing.expectEqualStrings("second request", queued.blocks);
        const next = try runtime.prepare(.{ .request = queued.blocks, .base_state = &canonical });
        defer runtime.discard(next);
        try std.testing.expectEqualStrings("FIRST_OWNED_REPLY", next.state.session_rt.agent.history.items[1].assistant.assistant);
        if (compact) {
            try std.testing.expect(std.mem.find(u8, next.state.session_rt.agent.history.items[0].compacted_summary.summary, "COMPACTED_PREFIX") != null);
        } else try std.testing.expectEqualStrings("PINNED_PREFIX", next.state.session_rt.agent.history.items[0].assistant.assistant);
    }
}

test "host queue cancellation and compaction never release the frozen admission prefix" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |compact| {
        var canonical = canonicalState();
        defer canonical.session_rt.deinit(alloc);
        try canonical.session_rt.appendAssistantHistoryTurn(alloc, "before", "pinned answer");
        var runtime = try rootRuntime(alloc, &canonical, null);
        defer runtime.deinit();
        var gate: ExecutionGate = .{};
        defer gate.release.set(io.getIo());
        const root = try runtime.prepare(.{ .request = "cancelled request", .base_state = &canonical });
        try gate.start(&runtime, root);
        try runtime.enqueueFollowUp(.{ .blocks = "queued request" });
        if (compact) try root.commitCompaction(.{ .summary = @constCast(types.context_handoff_open ++ "\ncompacted before cancellation\n" ++ types.context_handoff_close), .removed_turn_count = 1, .compaction_count = 1 }, null, .{ .turns = 1 });
        try std.testing.expect(runtime.cancelForeground());
        try std.testing.expectEqualStrings("pinned answer", root.base.history[0].assistant.assistant);
        gate.release.set(io.getIo());
        runtime.join();
        var queued = (try runtime.takeFollowUp(alloc)).?;
        defer queued.deinit(alloc);
        try std.testing.expectEqualStrings("queued request", queued.blocks);
        try std.testing.expectEqualStrings("pinned answer", root.base.history[0].assistant.assistant);
    }
}

test "host recovery uses current compacted execution history but retains preturn admission" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    const sync = io.suppressDurableSyncForTest();
    defer sync.restore();
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    try fixture.seedHistory(alloc, &canonical, "old request", "PRE_TURN_PREFIX");
    var runtime = try rootRuntime(alloc, &canonical, &fixture.writable);
    defer runtime.deinit();
    var paused: ExecutionGate = .{ .outcome = .interrupted };
    defer paused.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "recover request", .base_state = &canonical });
    try paused.start(&runtime, root);
    try root.commitCompaction(.{ .summary = @constCast(types.context_handoff_open ++ "\nCURRENT_EXECUTION_PREFIX\n" ++ types.context_handoff_close), .removed_turn_count = 1, .compaction_count = 1 }, null, .{ .turns = 1 });
    // Attribution takes canonical targets; main retired already-relative paths.
    const before_pause = try std.fs.path.join(alloc, &.{ fixture.home.root, "before-pause.zig" });
    defer alloc.free(before_pause);
    try root.rememberChangedFile(before_pause);
    root.state.session_rt.agent.storeRequestTokenCalibration("test-model", .{ .request = .{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 }, .exact_input_tokens = 90 });
    try root.state.session_rt.usage.recordCommittedLines(7, 2);
    var before = try root.state.session_rt.usage.snapshot(alloc);
    defer before.deinit(alloc);
    try root.persistUsage(before);
    try root.setRecoveryCheckpoint(checkpoint(root, "recover request"));
    paused.release.set(io.getIo());
    runtime.join();
    var resumed: ExecutionGate = .{};
    defer resumed.release.set(io.getIo());
    const continued = try runtime.prepare(.{ .request = "", .base_state = &canonical, .continue_recovery = true });
    try resumed.start(&runtime, continued);
    try std.testing.expectEqual(root.owner.id, continued.owner.id);
    try std.testing.expectEqualStrings("PRE_TURN_PREFIX", continued.base.history[0].assistant.assistant);
    try std.testing.expect(std.mem.find(u8, continued.state.session_rt.agent.history.items[0].compacted_summary.summary, "CURRENT_EXECUTION_PREFIX") != null);
    try std.testing.expectEqualStrings("test-model", continued.state.session_rt.agent.request_token_calibration.?.modelSlice());
    try std.testing.expectEqual(@as(usize, 90), continued.state.session_rt.agent.request_token_calibration.?.cost.exact_input_tokens);
    try continued.state.session_rt.usage.recordCommittedLines(3, 1);
    var after = try continued.state.session_rt.usage.snapshot(alloc);
    defer after.deinit(alloc);
    try continued.persistUsage(after);
    try root.persistUsage(before);
    var aggregate = try canonical.session_rt.usage.snapshot(alloc);
    defer aggregate.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 10), aggregate.lines_added);
    try std.testing.expectEqual(@as(u64, 3), aggregate.lines_removed);
    const paths = try continued.changedFiles(alloc);
    defer {
        for (paths) |path| alloc.free(path);
        alloc.free(paths);
    }
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("before-pause.zig", paths[0]);
    resumed.release.set(io.getIo());
    runtime.join();
}

test "host committed file attribution outlives bounded session undo and excludes sibling roots" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    var tracker: @import("../workspace/change_tracker.zig").ChangeTracker = .{};
    defer tracker.deinit(alloc);
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const first = try runtime.prepare(.{ .request = "many files", .base_state = &canonical });
    try gate.start(&runtime, first);
    for (0..105) |index| {
        var buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/workspace/file-{d}.zig", .{index});
        try first.rememberChangedFile(path);
        const tracked = try alloc.dupe(u8, path);
        errdefer alloc.free(tracked);
        try tracker.pushOperation(alloc, .{ .kind = .write, .path = tracked, .previous_content = null, .timestamp_ms = @intCast(index) });
    }
    try std.testing.expectEqual(@as(usize, 100), tracker.operationCount());
    const paths = try first.changedFiles(alloc);
    defer {
        for (paths) |path| alloc.free(path);
        alloc.free(paths);
    }
    try std.testing.expectEqual(@as(usize, 105), paths.len);
    // Workspace-relative attribution is sorted bytewise, so file-99 sorts last.
    try std.testing.expectEqualStrings("file-0.zig", paths[0]);
    try std.testing.expectEqualStrings("file-104.zig", paths[7]);
    try std.testing.expectEqualStrings("file-99.zig", paths[104]);
    gate.release.set(io.getIo());
    runtime.join();
    const second = try runtime.prepare(.{ .request = "sibling", .base_state = &canonical });
    defer runtime.discard(second);
    try second.rememberChangedFile("/workspace/second.zig");
    const sibling_paths = try second.changedFiles(alloc);
    defer {
        for (sibling_paths) |path| alloc.free(path);
        alloc.free(sibling_paths);
    }
    try std.testing.expectEqual(@as(usize, 1), sibling_paths.len);
    try std.testing.expectEqualStrings("second.zig", sibling_paths[0]);
    var journal = try tracker.snapshot(alloc);
    defer journal.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 100), journal.operations.len);
    try std.testing.expectEqualStrings("/workspace/file-104.zig", journal.operations[99].path);
}

fn completedBackgroundResult(runtime: *background.Runtime) !u64 {
    const store = &runtime.store.?;
    const id = try store.nextTurnId();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(runtime.alloc);
    _ = try store.detach(id, "background request", &base, null, &.{}, .{});
    try store.finish(id, .completed, "background reply", &.{});
    return id;
}

test "host admission reserves reminders before another root freezes and cancellation returns unread delivery once" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    const result_id = try completedBackgroundResult(&runtime);
    var cancelled_gate: ExecutionGate = .{};
    defer cancelled_gate.release.set(io.getIo());
    const cancelled = try runtime.prepare(.{ .request = "cancelled recipient", .base_state = &canonical, .skill_bindings = @constCast(&[_]codec.RecoverySkillBinding{.{ .name = @constCast("selected"), .path = @constCast("/skills/selected") }}) });
    try cancelled_gate.start(&runtime, cancelled);
    try std.testing.expect(runtime.store.?.hasUndeliveredAttachment(cancelled.owner.id));
    try std.testing.expectEqual(@as(usize, 0), cancelled.checkpoint.?.consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 1), cancelled.checkpoint.?.execution.steering.len);
    try std.testing.expectEqualStrings("cancelled recipient", cancelled.checkpoint.?.user.text);
    try std.testing.expectEqualStrings("selected", cancelled.checkpoint.?.skill_bindings[0].name);
    try std.testing.expectEqualStrings("/skills/selected", cancelled.checkpoint.?.skill_bindings[0].path);
    const later = try runtime.prepare(.{ .request = "later recipient", .base_state = &canonical });
    defer runtime.discard(later);
    try std.testing.expectEqual(@as(usize, 0), later.reminders.len);
    try std.testing.expect(runtime.cancelForeground());
    try cancelled.clearRecoveryCheckpoint();
    cancelled_gate.release.set(io.getIo());
    runtime.join();
    try std.testing.expect(!runtime.store.?.hasUndeliveredAttachment(cancelled.owner.id));
    const returned = try runtime.store.?.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, returned);
    try std.testing.expectEqual(@as(usize, 1), returned.len);
    var recipient_gate: ExecutionGate = .{};
    defer recipient_gate.release.set(io.getIo());
    const recipient = try runtime.prepare(.{ .request = "next recipient", .base_state = &canonical });
    try recipient_gate.start(&runtime, recipient);
    const admitted = recipient.checkpoint.?;
    try recipient.appendHistoryTurn(.{ .assistant = .{ .user = admitted.user, .assistant = @constCast("reported"), .execution = admitted.execution } });
    recipient_gate.release.set(io.getIo());
    runtime.join();
    var records = try runtime.store.?.list(alloc);
    defer records.deinit();
    const record = for (records.turns) |value| {
        if (value.turn_id == result_id) break value;
    } else return error.BackgroundResultMissing;
    try std.testing.expect(record.attachment.?.delivered);
    try std.testing.expectEqual(recipient.owner.id, record.attachment.?.recipient_turn_id);
    const after = try runtime.store.?.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "host idle reminder is copied without consumption until successful admission" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    _ = try canonical.session_rt.agent.recordHostReminder(.setting_change, "idle change", "setting:idle");
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    const failed = try runtime.prepare(.{ .request = "failed admission", .base_state = &canonical });
    try std.testing.expectEqual(@as(usize, 1), failed.state.session_rt.agent.pending_reminders.items.len);
    runtime.discard(failed);
    try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const admitted = try runtime.prepare(.{ .request = "admitted", .base_state = &canonical });
    try gate.start(&runtime, admitted);
    try std.testing.expectEqual(@as(usize, 1), admitted.state.session_rt.agent.pending_reminders.items.len);
    try std.testing.expectEqualStrings("setting:idle", admitted.state.session_rt.agent.pending_reminders.items[0].id);
    try std.testing.expectEqual(@as(usize, 0), canonical.session_rt.agent.pending_reminders.items.len);
    gate.release.set(io.getIo());
    runtime.join();
}

test "host cancellation defers only foreground admission and publishes aborted history before followup" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    const sync = io.suppressDurableSyncForTest();
    defer sync.restore();
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, &fixture.writable);
    defer runtime.deinit();
    var background_gate: ExecutionGate = .{};
    defer background_gate.release.set(io.getIo());
    const detached = try runtime.prepare(.{ .request = "background", .base_state = &canonical });
    try background_gate.start(&runtime, detached);
    _ = try runtime.detach();
    try std.testing.expect(runtime.cancelBackground(detached.owner.id));
    try std.testing.expect(!runtime.admissionDeferred());
    var foreground_gate: ExecutionGate = .{};
    defer foreground_gate.release.set(io.getIo());
    const foreground = try runtime.prepare(.{ .request = "cancelled request", .base_state = &canonical });
    try foreground_gate.start(&runtime, foreground);
    _ = try runtime.steer(.{ .text = @constCast("steering") });
    try std.testing.expect(!runtime.admissionDeferred());
    try foreground.setRecoveryCheckpoint(checkpoint(foreground, "cancelled request"));
    try foreground.recordEvent(.{ .assistant_presentation = .{ .text = @constCast("unpublished partial output") } });
    try std.testing.expect(runtime.cancelForeground());
    try std.testing.expect(runtime.admissionDeferred());
    try std.testing.expectError(error.RootAdmissionDeferred, runtime.prepare(.{ .request = "ordinary followup", .base_state = &canonical }));
    try runtime.enqueueFollowUp(.{ .blocks = "ordinary followup" });
    try std.testing.expect((try runtime.takeFollowUp(alloc)) == null);
    background_gate.release.set(io.getIo());
    foreground_gate.release.set(io.getIo());
    runtime.join();
    try std.testing.expect(!runtime.admissionDeferred());
    var queued = (try runtime.takeFollowUp(alloc)).?;
    defer queued.deinit(alloc);
    const next = try runtime.prepare(.{ .request = queued.blocks, .base_state = &canonical });
    defer runtime.discard(next);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try session.appendHistoryChatMessages(arena.allocator(), &messages, next.state.session_rt.agent.history.items);
    try messages.append(arena.allocator(), .{ .role = .user, .content = queued.blocks });
    const body = try @import("../../providers/chat_completions_protocol.zig").build_request(alloc, .{ .model = "test-model", .messages = messages.items, .tool_choice = .none, .provider_options = .{} }, .{});
    defer alloc.free(body);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "<turn_aborted>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "ordinary followup"));
    try std.testing.expect(std.mem.find(u8, body, "<user_steering>") == null);
    try std.testing.expect(std.mem.find(u8, body, "unpublished partial output") == null);
    try std.testing.expect(!foreground.owner.was_backgrounded);
}

test "host root failures preserve semantic catalogs and the service accepts the next request" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    for ([_]anyerror{ error.OutOfMemory, error.NoSpaceLeft, error.WriteFailed, error.SyntaxError }) |failure| {
        var canonical = canonicalState();
        defer canonical.session_rt.deinit(alloc);
        var runtime = try rootRuntime(alloc, &canonical, null);
        defer runtime.deinit();
        var gate: ExecutionGate = .{ .failure = failure };
        defer gate.release.set(io.getIo());
        const root = try runtime.prepare(.{ .request = "raw model prompt", .base_state = &canonical });
        root.owner.worker.setPresentationLocale(.ja);
        try gate.start(&runtime, root);
        root.owner.worker.setPresentationLocale(.zh);
        gate.release.set(io.getIo());
        runtime.join();
        var events = root.owner.worker.takeEvents();
        defer {
            for (events.items) |event| worker.freeWorkerEvent(std.heap.c_allocator, event);
            events.deinit(std.heap.c_allocator);
        }
        var count: usize = 0;
        for (events.items) |event| if (event == .error_text) {
            count += 1;
            const en = try event.error_text.body.render(alloc, .en);
            defer alloc.free(en);
            try std.testing.expect(std.mem.find(u8, en, "request failed") != null);
            try std.testing.expect(std.mem.find(u8, en, @errorName(failure)) != null);
            const ja = try event.error_text.body.render(alloc, .ja);
            defer alloc.free(ja);
            const zh = try event.error_text.body.render(alloc, .zh);
            defer alloc.free(zh);
            try std.testing.expect(!std.mem.eql(u8, en, ja));
            try std.testing.expect(!std.mem.eql(u8, en, zh));
            if (failure == error.SyntaxError) {
                const detail = try localized_text.text(.app_input, "json_syntax").render(alloc, .ja);
                defer alloc.free(detail);
                try std.testing.expect(std.mem.find(u8, ja, detail) != null);
            }
        };
        try std.testing.expectEqual(@as(usize, 1), count);
        try std.testing.expectEqual(coordinator.State.failed, root.owner.state);
        const next = try runtime.prepare(.{ .request = "recovery", .base_state = &canonical });
        var recovered: ExecutionGate = .{};
        defer recovered.release.set(io.getIo());
        try recovered.start(&runtime, next);
        recovered.release.set(io.getIo());
        runtime.join();
        try std.testing.expectEqual(coordinator.State.completed, next.owner.state);
        try std.testing.expect(!runtime.liveness().active());
    }
}

test "host compaction failure suppression requires exact error operation and turn provenance" {
    const alloc = std.testing.allocator;
    const activity = @import("../output/compaction_activity.zig");
    const failures = @import("../agent/work_failure.zig");
    const id: activity.OperationId = @enumFromInt(1);
    const task: worker.WorkItem = .{ .compact_context = .{ .operation_id = id, .turn_id = 7, .model = @constCast("model"), .api_key = @constCast("fixture"), .history = &.{} } };
    const provenance: activity.ErrorProvenance = .{ .operation_id = id, .turn_id = 7, .err = error.InvalidCompactionHandoff };
    try std.testing.expect((try failures.body(alloc, task, provenance, provenance.err)) == null);
    const missing = (try failures.body(alloc, task, null, provenance.err)).?;
    defer missing.deinit(alloc);
    const unrelated = (try failures.body(alloc, task, provenance, error.OutOfMemory)).?;
    defer unrelated.deinit(alloc);
    var stale = provenance;
    stale.operation_id = @enumFromInt(2);
    const wrong_operation = (try failures.body(alloc, task, stale, provenance.err)).?;
    defer wrong_operation.deinit(alloc);
    stale = provenance;
    stale.turn_id = 8;
    const wrong_turn = (try failures.body(alloc, task, stale, provenance.err)).?;
    defer wrong_turn.deinit(alloc);
    const prompt: worker.WorkItem = .{ .prompt = .{ .turn_id = 7, .prompt = @constCast("next"), .images = &.{}, .model = @constCast("model"), .api_key = @constCast("fixture"), .permission_mode = .ask, .history = &.{}, .grants = &.{} } };
    try std.testing.expect((try failures.body(alloc, prompt, provenance, provenance.err)) == null);
    const wrong_prompt_turn = (try failures.body(alloc, prompt, stale, provenance.err)).?;
    defer wrong_prompt_turn.deinit(alloc);
    const no_prompt_provenance = (try failures.body(alloc, prompt, null, provenance.err)).?;
    defer no_prompt_provenance.deinit(alloc);
    try std.testing.expect((try failures.body(alloc, prompt, null, error.RouteRecoveryStopped)) == null);
}

test "host durable root history is owned before client delivery and late command output retains its root" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    const sync = io.suppressDurableSyncForTest();
    defer sync.restore();
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, &fixture.writable);
    defer runtime.deinit();
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "request", .base_state = &canonical });
    try gate.start(&runtime, root);
    const turn = try session.makeAssistantTurn(alloc, "request", "reply");
    defer types.freeHistoryTurn(alloc, turn);
    try root.appendHistoryTurn(turn);
    // The new owner commits canonical history itself, never through a client.
    // Both runtime projections own their bytes independently of the input.
    try std.testing.expectEqual(@as(usize, 1), root.state.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.history.items.len);
    {
        var durable = try fixture.durableHistory(alloc);
        defer durable.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), durable.turns.len);
    }
    try std.testing.expect(root.state.session_rt.agent.history.items[0].assistant.assistant.ptr != canonical.session_rt.agent.history.items[0].assistant.assistant.ptr);
    turn.assistant.assistant[0] = 'X';
    try std.testing.expectEqualStrings("reply", root.state.session_rt.agent.history.items[0].assistant.assistant);
    try std.testing.expectEqualStrings("reply", canonical.session_rt.agent.history.items[0].assistant.assistant);
    try std.testing.expect(root.owner.history_committed);
    gate.release.set(io.getIo());
    runtime.join();
    try root.recordEvent(.{ .command_output = .{ .lifecycle_id = .{ .turn_id = root.owner.id, .call_id = "shell" }, .stream = .stdout, .text = @constCast("late output") } });
    var events = root.owner.worker.takeEvents();
    defer {
        for (events.items) |event| worker.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
    }
    var count: usize = 0;
    for (events.items) |event| if (event == .command_output) {
        count += 1;
        try std.testing.expectEqualStrings("late output", event.command_output.text);
        try std.testing.expectEqual(root.owner.id, event.command_output.lifecycle_id.?.turn_id);
    };
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "host required MCP discovery retains leased semantic failure and locale independent model catalog" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded or builtin.os.tag == .windows or builtin.cpu.arch.isWasm()) return test_tier.skip(.platform_unsupported, "requires native POSIX discovery threads");
    const alloc = std.testing.allocator;
    const mcp_mod = @import("../mcp/mcp_runtime.zig");
    const catalog = @import("../mcp/model_catalog.zig");
    var runtime = mcp_mod.McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "required-raw-name"), .command = try alloc.dupe(u8, "/reirin-i18n-missing-server"), .required = true });
    const Waiter = struct {
        runtime: *mcp_mod.McpRuntime,
        result: anyerror!?localized_text.LocalizedText = null,
        entered: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.result = self.wait();
        }

        fn wait(self: *@This()) !?localized_text.LocalizedText {
            if (!self.runtime.acquireUse()) return error.McpRuntimeUnavailable;
            defer self.runtime.releaseUse();
            self.entered.set(io.getIo());
            try self.runtime.waitForRequiredDiscovery(null);
            return self.runtime.requiredStartupFailureText(std.testing.allocator, 0);
        }
    };
    runtime.server_mutex.lockUncancelable(io.getIo());
    var held = true;
    var waiter_thread: ?std.Thread = null;
    defer {
        if (held) runtime.server_mutex.unlock(io.getIo());
        if (waiter_thread) |thread| thread.join();
    }
    runtime.startDiscovery(.{});
    var waiter: Waiter = .{ .runtime = &runtime };
    waiter_thread = try io.spawnThread(.{}, Waiter.run, .{&waiter});
    try waiter.entered.waitTimeout(io.getIo(), timeout);
    try std.testing.expect(runtime.isDiscovering());
    runtime.lifecycle_mutex.lockUncancelable(io.getIo());
    const leased = runtime.active_users;
    runtime.lifecycle_mutex.unlock(io.getIo());
    try std.testing.expectEqual(@as(usize, 1), leased);
    held = false;
    runtime.server_mutex.unlock(io.getIo());
    waiter_thread.?.join();
    waiter_thread = null;
    const failure = (try waiter.result).?;
    defer failure.deinit(alloc);
    const expected = (try runtime.requiredStartupFailureText(alloc, 0)).?;
    defer expected.deinit(alloc);
    var before = try runtime.snapshotModelCatalog(alloc, .{}, true);
    defer before.deinit(alloc);
    var baseline: catalog.Baseline = .{};
    defer baseline.deinit(alloc);
    const first_notice = try baseline.observe(alloc, alloc, before.servers);
    defer if (first_notice) |notice| alloc.free(notice);
    var rendered_before = try catalog.render(alloc, before);
    defer rendered_before.deinit(alloc);
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .ja, .zh }) |locale| {
        const rendered = try failure.render(alloc, locale);
        defer alloc.free(rendered);
        const expected_rendered = try expected.render(alloc, locale);
        defer alloc.free(expected_rendered);
        try std.testing.expectEqualStrings(expected_rendered, rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "required-raw-name") != null);
    }
    var after = try runtime.snapshotModelCatalog(alloc, .{}, true);
    defer after.deinit(alloc);
    var rendered_after = try catalog.render(alloc, after);
    defer rendered_after.deinit(alloc);
    try std.testing.expectEqualStrings(rendered_before.text, rendered_after.text);
    const change = try baseline.observe(alloc, alloc, after.servers);
    defer if (change) |notice| alloc.free(notice);
    try std.testing.expect(change == null);
    runtime.lifecycle_mutex.lockUncancelable(io.getIo());
    const remaining = runtime.active_users;
    runtime.lifecycle_mutex.unlock(io.getIo());
    try std.testing.expectEqual(@as(usize, 0), remaining);
}

test "host setting reminders target only foreground and idle inbox survives rejected admission" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    var first_gate: ExecutionGate = .{};
    defer first_gate.release.set(io.getIo());
    const first = try runtime.prepare(.{ .request = "first", .base_state = &canonical });
    try first_gate.start(&runtime, first);
    _ = try runtime.detach();
    var second_gate: ExecutionGate = .{};
    defer second_gate.release.set(io.getIo());
    const second = try runtime.prepare(.{ .request = "second", .base_state = &canonical });
    try second_gate.start(&runtime, second);
    try std.testing.expect(try runtime.recordForegroundOrNextReminder(.setting_change, "style changed", "setting:foreground"));
    try std.testing.expectEqual(@as(usize, 0), first.state.session_rt.agent.pending_reminders.items.len);
    // The second root also owns its background-context note about the first.
    const second_reminders = second.state.session_rt.agent.pending_reminders.items;
    try std.testing.expectEqual(@as(usize, 2), second_reminders.len);
    try std.testing.expectEqualStrings("background-context:2", second_reminders[0].id);
    try std.testing.expectEqualStrings("setting:foreground", second_reminders[1].id);
    try std.testing.expectEqual(@as(usize, 0), canonical.session_rt.agent.pending_reminders.items.len);
    first_gate.release.set(io.getIo());
    second_gate.release.set(io.getIo());
    runtime.join();
    try std.testing.expect(try runtime.recordForegroundOrNextReminder(.setting_change, "idle change", "setting:idle"));
    try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
    const rejected = try runtime.prepare(.{ .request = "failed admission", .base_state = &canonical });
    runtime.discard(rejected);
    try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
    try std.testing.expectEqualStrings("setting:idle", canonical.session_rt.agent.pending_reminders.items[0].id);
}

test "host finalization latch rejects subsequent admission without draining pending output" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var canonical = canonicalState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, null);
    defer runtime.deinit();
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "first", .base_state = &canonical });
    try gate.start(&runtime, root);
    try root.recordEvent(.{ .assistant_presentation = .{ .text = @constCast("pending") } });
    root.owner.worker.latchFinalizationFailure(.{ .turn_id = root.owner.id, .outcome = .failed });
    for (0..2) |_| try std.testing.expectError(error.TurnFinalizationDeliveryFailed, runtime.prepare(.{ .request = "must not start", .base_state = &canonical }));
    var events = root.owner.worker.takeEvents();
    defer {
        for (events.items) |event| worker.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("pending", events.items[0].assistant_presentation.text);
    gate.release.set(io.getIo());
    runtime.join();
}

test "host unaccepted durable finish stops the suffix without committing or admitting another root" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, &fixture.writable);
    defer runtime.deinit();
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "first", .base_state = &canonical });
    try gate.start(&runtime, root);
    const Fault = struct {
        calls: usize = 0,

        fn sync(raw: ?*anyopaque, file: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == 1) return error.InputOutput;
            try io.syncFile(file);
        }
    };
    var fault: Fault = .{};
    fixture.writable.conversation_writer.test_sync_ops = .{ .ctx = &fault, .sync_file = Fault.sync };
    const turn = try session.makeAssistantTurn(alloc, "request", "must not commit");
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expectError(error.InputOutput, root.appendHistoryTurn(turn));
    try std.testing.expectEqual(@as(usize, 0), root.state.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), canonical.session_rt.agent.history.items.len);
    {
        var durable = try fixture.durableHistory(alloc);
        defer durable.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), durable.turns.len);
    }
    try std.testing.expect(!root.owner.history_committed);
    try std.testing.expectError(error.TurnFinalizationDeliveryFailed, root.appendHistoryTurn(turn));
    try std.testing.expectError(error.TurnFinalizationDeliveryFailed, runtime.prepare(.{ .request = "suffix", .base_state = &canonical }));
    fixture.writable.conversation_writer.test_sync_ops = .{};
    gate.release.set(io.getIo());
    runtime.join();
}

test "host presentation failure retains pending output and commits every completed finish exactly once" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const alloc = std.testing.allocator;
    const sync = io.suppressDurableSyncForTest();
    defer sync.restore();
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    const Presentation = struct {
        calls: usize = 0,

        fn deliver(raw: *anyopaque, _: u64, _: worker.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.InjectedTranscriptUpdateFailure;
        }
    };
    var presentation: Presentation = .{};
    var runtime = try background.Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = &fixture.writable,
        .write_mutex = &canonical.session_write_mutex,
        .output_context = &presentation,
        .output_fn = Presentation.deliver,
    });
    defer runtime.deinit();
    var gate: ExecutionGate = .{};
    defer gate.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "request", .base_state = &canonical });
    try gate.start(&runtime, root);
    try std.testing.expectError(error.RootOutputDeliveryFailed, root.emitOutput(.{ .assistant_presentation = .{ .text = @constCast("transient output") } }));
    for ([_][]const u8{ "first answer", "second answer" }) |answer| {
        const turn = try session.makeAssistantTurn(alloc, "request", answer);
        defer types.freeHistoryTurn(alloc, turn);
        try root.appendHistoryTurn(turn);
        try std.testing.expectError(error.RootOutputDeliveryFailed, root.emitOutput(.{ .finish_prompt = .{ .turn = turn, .terminal_outcome = .completed } }));
    }
    try std.testing.expectEqual(@as(usize, 1), presentation.calls);
    try std.testing.expectEqual(@as(?anyerror, error.InjectedTranscriptUpdateFailure), root.output_failure);
    try std.testing.expectEqual(@as(usize, 2), canonical.session_rt.agent.history.items.len);
    {
        var durable = try fixture.durableHistory(alloc);
        defer durable.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), durable.turns.len);
        try std.testing.expectEqualStrings("first answer", durable.turns[0].assistant.assistant);
        try std.testing.expectEqualStrings("second answer", durable.turns[1].assistant.assistant);
    }
    var events = root.owner.worker.takeEvents();
    defer {
        for (events.items) |event| worker.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
    }
    var finishes: usize = 0;
    for (events.items) |event| if (event == .finish_prompt) {
        try std.testing.expectEqualStrings(if (finishes == 0) "first answer" else "second answer", event.finish_prompt.turn.assistant.assistant);
        finishes += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), finishes);
    try std.testing.expectEqual(@as(usize, 2), canonical.session_rt.agent.history.items.len);
    gate.release.set(io.getIo());
    runtime.join();
    try std.testing.expectEqual(coordinator.State.completed, root.owner.state);
}

test "host recovery drains profile usage before cloning continuation without canonical locks" {
    try test_tier.requireSlow();
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "root execution requires threads");
    const usage_mod = @import("../session/session_usage.zig");
    const Publication = struct {
        runtime: *background.Runtime,
        write_mutex: *std.Io.Mutex,
        available: bool = false,
        settled: usize = 0,
        coordinator_unlocked: bool = false,
        writer_unlocked: bool = false,

        fn publish(raw: *anyopaque, event: usage_mod.usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event != .generation) return;
            if (!self.available) return error.ProfileUnavailable;
            self.coordinator_unlocked = self.runtime.coordinator.mutex.tryLock();
            if (self.coordinator_unlocked) self.runtime.coordinator.mutex.unlock(io.getIo());
            self.writer_unlocked = self.write_mutex.tryLock();
            if (self.writer_unlocked) self.write_mutex.unlock(io.getIo());
            self.settled += 1;
        }
    };
    const alloc = std.testing.allocator;
    const sync = io.suppressDurableSyncForTest();
    defer sync.restore();
    var fixture: DurableSession = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var canonical = canonicalState();
    canonical.workspace_root = fixture.home.root;
    defer canonical.session_rt.deinit(alloc);
    var runtime = try rootRuntime(alloc, &canonical, &fixture.writable);
    defer runtime.deinit();
    var paused: ExecutionGate = .{ .outcome = .interrupted };
    defer paused.release.set(io.getIo());
    const root = try runtime.prepare(.{ .request = "recover billing owner", .base_state = &canonical });
    try paused.start(&runtime, root);
    try root.setRecoveryCheckpoint(checkpoint(root, "recover billing owner"));
    var publication: Publication = .{ .runtime = &runtime, .write_mutex = &canonical.session_write_mutex };
    // This is the profile-ledger system boundary. The first attempt is not
    // durable; recovery must settle its retained fact before freezing usage.
    root.state.session_rt.usage.configurePublicationSink(.{ .context = &publication, .allocator = alloc, .publish = Publication.publish });
    const sequence = try root.state.session_rt.usage.reserveInvocation(.general);
    try root.state.session_rt.usage.finishObservedInvocation(alloc, sequence, 1, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", "https://ai-gateway.vercel.sh", null);
    try root.state.session_rt.usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });
    var pending = try root.state.session_rt.usage.snapshot(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.publication_backlog.len);
    paused.release.set(io.getIo());
    runtime.join();
    publication.available = true;
    const continued = try runtime.prepare(.{ .request = "", .base_state = &canonical, .continue_recovery = true });
    defer runtime.discard(continued);
    var settled = try continued.state.session_rt.usage.snapshot(alloc);
    defer settled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), publication.settled);
    try std.testing.expect(publication.coordinator_unlocked);
    try std.testing.expect(publication.writer_unlocked);
    try std.testing.expectEqual(@as(usize, 0), settled.publication_backlog.len);
    try std.testing.expectEqual(@as(u64, 10), settled.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), settled.output_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), settled.total_cost, 1e-12);
}

test "host prepared admission releases coordinator and transfers only frozen idle reminder ids on commit" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "staged root admission requires threads");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |commit| {
        var canonical = canonicalState();
        defer canonical.session_rt.deinit(alloc);
        var runtime = try rootRuntime(alloc, &canonical, null);
        defer runtime.deinit();
        try std.testing.expect(try runtime.recordForegroundOrNextReminder(.setting_change, "early note", "setting:early"));
        var gate: ExecutionGate = .{};
        defer gate.release.set(io.getIo());
        const root = try runtime.prepare(.{ .request = "staged root", .base_state = &canonical });
        var transferred = false;
        defer if (!transferred) runtime.discard(root);
        var prepared = try runtime.prepareStart(root, &gate, ExecutionGate.run, ExecutionGate.destroy);
        defer prepared.deinit();
        try std.testing.expect(!gate.entered.isSet());
        try std.testing.expect(!root.admitted);
        const LateReminder = struct {
            runtime: *background.Runtime,
            done: std.Io.Event = .unset,
            result: anyerror!bool = false,

            fn run(self: *@This()) void {
                self.result = self.runtime.recordForegroundOrNextReminder(.setting_change, "late note", "setting:late");
                self.done.set(io.getIo());
            }
        };
        var late: LateReminder = .{ .runtime = &runtime };
        const late_thread = try io.spawnThread(.{}, LateReminder.run, .{&late});
        defer {
            // If the old token kept coordinator locked, the bounded wait fails
            // and aborting the token still releases the test's waiting thread.
            prepared.deinit();
            late_thread.join();
        }
        try late.done.waitTimeout(io.getIo(), timeout);
        try std.testing.expect(try late.result);
        try std.testing.expect(!gate.entered.isSet());
        try std.testing.expectEqual(@as(usize, 2), canonical.session_rt.agent.pending_reminders.items.len);
        try std.testing.expectEqualStrings("setting:early", canonical.session_rt.agent.pending_reminders.items[0].id);
        try std.testing.expectEqualStrings("setting:late", canonical.session_rt.agent.pending_reminders.items[1].id);
        try std.testing.expectEqual(@as(usize, 1), root.state.session_rt.agent.pending_reminders.items.len);
        try std.testing.expectEqualStrings("setting:early", root.state.session_rt.agent.pending_reminders.items[0].id);
        if (!commit) {
            prepared.deinit();
            try std.testing.expect(!gate.entered.isSet());
            try std.testing.expect(!gate.destroyed);
            try std.testing.expect(!root.admitted);
            try std.testing.expect(!runtime.liveness().active());
            try std.testing.expectEqual(@as(usize, 2), canonical.session_rt.agent.pending_reminders.items.len);
            continue;
        }
        prepared.commit();
        transferred = true;
        try gate.entered.waitTimeout(io.getIo(), timeout);
        try std.testing.expect(root.admitted);
        try std.testing.expectEqual(@as(usize, 1), root.state.session_rt.agent.pending_reminders.items.len);
        try std.testing.expectEqualStrings("setting:early", root.state.session_rt.agent.pending_reminders.items[0].id);
        try std.testing.expectEqual(@as(usize, 1), canonical.session_rt.agent.pending_reminders.items.len);
        try std.testing.expectEqualStrings("setting:late", canonical.session_rt.agent.pending_reminders.items[0].id);
        gate.release.set(io.getIo());
        runtime.join();
    }
}
