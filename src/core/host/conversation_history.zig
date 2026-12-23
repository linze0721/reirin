//! Full visible conversation sources, distinct from compacted provider context.
//! Native archives are visited one turn at a time without acquiring a writer.
const std = @import("std");
const session_store = @import("../session/session_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_host = @import("session_host.zig");
const transcript = @import("transcript.zig");
const types = @import("../shared/types.zig");
const host_target = @import("../hosts/target.zig");
const Allocator = std.mem.Allocator;

const Source = union(enum) {
    durable: struct { store: *const session_store.Store, session_id: []const u8 },
    history: []const types.HistoryTurn,
};

fn source(active: *session_host.State) Source {
    if (comptime host_target.is_wasm) {
        return .{ .history = active.session_rt.agent.history.items };
    }
    if (active.writable) |*writable| if (active.store) |*store| {
        return .{ .durable = .{ .store = store, .session_id = writable.active_id } };
    };
    return .{ .history = active.session_rt.agent.history.items };
}

fn visitSource(alloc: Allocator, input: Source, visitor: anytype) !void {
    switch (input) {
        .durable => |durable| try durable.store.visitConversationHistory(alloc, durable.session_id, visitor),
        .history => |history| for (history) |turn| try visitor.append(turn),
    }
}

/// Caller holds active.session_write_mutex. append(turn) borrows each turn only
/// until it returns; visitors must copy any retained bytes. No writer is opened.
pub fn visit(alloc: Allocator, active: *session_host.State, visitor: anytype) !void {
    try visitSource(alloc, source(active), visitor);
}

/// The caller authorizes the listed session before visiting. Like the active
/// variant, turns are borrowed per append and no writable session is acquired.
pub fn visitReadOnly(alloc: Allocator, store: *const session_store.Store, session_id: []const u8, visitor: anytype) !void {
    try visitSource(alloc, .{ .durable = .{ .store = store, .session_id = session_id } }, visitor);
}

const Projection = struct {
    model: *transcript.TranscriptModel,
    ordinal: usize = 0,
    include_compaction: bool,

    pub fn append(self: *Projection, turn: types.HistoryTurn) !void {
        const ordinal = self.ordinal;
        self.ordinal += 1;
        if (!self.include_compaction and turn == .compacted_summary) return;
        try self.model.appendHistory(turn, ordinal);
    }
};

fn projectSource(alloc: Allocator, input: Source, checkpoint: ?session_codec.RecoveryCheckpoint, model: *transcript.TranscriptModel, preserve_queue: bool) !void {
    var replacement = transcript.TranscriptModel.init(alloc);
    defer replacement.deinit();
    try replacement.setSession(model.capability, model.workspace_root);
    replacement.setDetailRetainer(model.detail_retainer);
    replacement.tool_registry = model.tool_registry;
    var projection: Projection = .{ .model = &replacement, .include_compaction = input == .durable };
    try visitSource(alloc, input, &projection);
    if (checkpoint) |pending| try replacement.appendPendingCheckpoint(pending);
    try model.adoptHistory(&replacement, preserve_queue);
}

/// Caller holds the model's host mutex and active.session_write_mutex. A failed
/// read/projection leaves the published model intact. Existing model limits and
/// full-result capabilities apply equally to archive and context fallback turns.
/// A pending checkpoint is projected last without committing or terminating it.
pub fn project(alloc: Allocator, active: *session_host.State, model: *transcript.TranscriptModel, preserve_queue: bool) !void {
    const checkpoint = if (active.writable) |writable| writable.state.recovery_checkpoint else null;
    try projectSource(alloc, source(active), checkpoint, model, preserve_queue);
}

/// A listed child's authorized read-only capability/workspace must already be
/// installed on model. The caller retains the Store and controls read lifetime;
/// this does not attach the child, acquire its writer, or retain an archive copy.
pub fn projectReadOnly(alloc: Allocator, store: *const session_store.Store, session_id: []const u8, model: *transcript.TranscriptModel) !void {
    try projectSource(alloc, .{ .durable = .{ .store = store, .session_id = session_id } }, null, model, false);
}

test "conversation projection falls back to nondurable context without exposing internal compaction text" {
    const alloc = std.testing.allocator;
    var active: session_host.State = .{
        .session_id = @constCast("restricted-projection"),
        .model = @constCast("test-model"),
        .mode = "ask",
        .workspace_root = "/workspace",
        .api_key = "",
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
    defer active.session_rt.deinit(alloc);
    try active.session_rt.agent.history.append(alloc, try types.dupeHistoryTurn(alloc, .{ .compacted_summary = .{ .summary = @constCast("INTERNAL_HANDOFF_MUST_NOT_BE_VISIBLE"), .removed_turn_count = 3, .compaction_count = 1 } }));
    try active.session_rt.appendAssistantHistoryTurn(alloc, "retained request", "retained answer");
    var model = transcript.TranscriptModel.init(alloc);
    defer model.deinit();
    try model.setSession(null, active.workspace_root);
    active.session_write_mutex.lockUncancelable(@import("../shared/io.zig").getIo());
    defer active.session_write_mutex.unlock(@import("../shared/io.zig").getIo());
    try project(alloc, &active, &model, false);
    const encoded = try std.json.Stringify.valueAlloc(alloc, model.blocks.items, .{});
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "retained request") != null);
    try std.testing.expect(std.mem.find(u8, encoded, "retained answer") != null);
    try std.testing.expect(std.mem.find(u8, encoded, "INTERNAL_HANDOFF_MUST_NOT_BE_VISIBLE") == null);
    try std.testing.expectEqual(@as(usize, 2), model.blocks.items.len);
}

test "conversation projection cold loads pending checkpoint after canonical turns without terminal state" {
    try @import("test_tier").requireSlow();
    const io_mod = @import("../shared/io.zig");
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |has_committed_turn| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        var active: session_host.State = .{
            .session_id = @constCast("pending-projection"),
            .model = @constCast("test-model"),
            .mode = "ask",
            .workspace_root = workspace,
            .api_key = "",
            .agent_step_limit = 4,
            .max_tool_result_bytes = 1024,
            .fast_mode = false,
            .effort = .auto,
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = .{},
            .cancel_flag = .init(false),
            .pending_prompt_id = null,
        };
        defer active.session_rt.deinit(alloc);
        active.store = try session_store.Store.initFromHome(alloc, home, workspace);
        defer active.store.?.deinit(alloc);
        const initial: session_codec.DurableSessionState = .{
            .id = active.session_id,
            .origin_workspace_root = @constCast(workspace),
            .workspace_root = @constCast(workspace),
            .created_at_ms = 10,
            .updated_at_ms = 10,
            .conversation_language = .literal("en"),
            .preferences = .{ .model = active.model, .effort = .auto, .fast_mode = false },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        };
        var calls = [_]types.ToolCall{.{ .id = "saved-read", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\"}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("saved-read"), .tool_name = @constCast("read_file"), .output = @constCast("saved read contents"), .status = .success, .output_bytes = 19, .stored_output_bytes = 19 }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        const checkpoint: session_codec.RecoveryCheckpoint = .{
            .turn_id = 41,
            .user = .{ .text = @constCast("inspect notes") },
            .assistant_source = @constCast("Partial answer"),
            .execution = .{ .tool_steps = &steps },
            .cause = .network_interrupted,
            .action = .paused,
            .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = active.model },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 2,
            .consumed_provider_attempts = 1,
        };
        {
            var writer = try active.store.?.startWritableSession(alloc, initial);
            defer writer.deinit(alloc);
            if (has_committed_turn) _ = try writer.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .turn = .{ .assistant = .{ .user = .{ .text = checkpoint.user.text, .root_turn_id = 40 }, .assistant = @constCast("prior canonical answer") } },
            } }, 20);
            _ = try writer.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 30);
        }
        active.writable = try active.store.?.resumeForWrite(alloc, active.session_id);
        defer active.writable.?.deinit(alloc);
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        var model = transcript.TranscriptModel.init(alloc);
        defer model.deinit();
        try model.setSession(try active.writable.?.childCapability(), workspace);
        try model.setChildren(&.{.{ .child_id = "child", .session_id = "child-session", .state = "running", .title = .{ .literal = "Child" } }});
        try model.setChildActivity(&.{.{ .id = "child", .kind = "subagent", .title = .{ .literal = "Child" } }});
        try model.setBackground(&.{.{ .turn_id = "t42", .title = "Other root", .state = "running", .started_at_ms = 30 }});
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        try project(alloc, &active, &model, false);
        const pending_start: usize = if (has_committed_turn) 2 else 0;
        try std.testing.expectEqual(pending_start + 3, model.blocks.items.len);
        const prompt_id = try alloc.dupe(u8, model.blocks.items[pending_start].block_id);
        defer alloc.free(prompt_id);
        const tool_id = try alloc.dupe(u8, model.blocks.items[pending_start + 1].block_id);
        defer alloc.free(tool_id);
        var queued = try model.prepareQueuedUser(.{ .block_id = "queued-card", .kind = .user, .text = .{ .literal = "next request" }, .queued = "follow_up" });
        defer queued.deinit(alloc);
        model.commitQueuedUser(&queued);
        const checkpoint_before = try session_codec.encodeRecoveryCheckpoint(alloc, active.writable.?.state.recovery_checkpoint.?);
        defer alloc.free(checkpoint_before);
        if (has_committed_turn) {
            const accepted = try std.json.Stringify.valueAlloc(alloc, model.blocks.items, .{});
            defer alloc.free(accepted);
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
                project(failing.allocator(), &active, &model, true) catch |err| {
                    if (err != error.OutOfMemory) return err;
                    const unchanged = try std.json.Stringify.valueAlloc(alloc, model.blocks.items, .{});
                    defer alloc.free(unchanged);
                    try std.testing.expectEqualStrings(accepted, unchanged);
                    continue;
                };
                break;
            }
        }
        for (0..2) |_| {
            try project(alloc, &active, &model, true);
            try std.testing.expectEqual(pending_start + 4, model.blocks.items.len);
            try std.testing.expectEqualStrings(prompt_id, model.blocks.items[pending_start].block_id);
            try std.testing.expectEqualStrings(tool_id, model.blocks.items[pending_start + 1].block_id);
            try std.testing.expectEqualStrings("t41", model.blocks.items[pending_start].turn_id.?);
            try std.testing.expectEqualStrings("completed", model.blocks.items[pending_start + 1].status.?);
            try std.testing.expectEqualStrings("saved read contents", model.blocks.items[pending_start + 1].output.?);
            try std.testing.expectEqualStrings("Partial answer", model.blocks.items[pending_start + 2].text.?.literal);
            try std.testing.expectEqualStrings("queued-card", model.blocks.items[pending_start + 3].block_id);
            try std.testing.expectEqualStrings("child", model.children[0].child_id);
            try std.testing.expectEqualStrings("child", model.activity[0].id);
            try std.testing.expectEqualStrings("t42", model.background[0].turn_id);
            try std.testing.expectEqual(@as(usize, 0), model.pendingEvents().len);
            try std.testing.expectEqual(transcript.Phase.idle, model.status.phase);
            try std.testing.expect(!model.active);
            try std.testing.expect(!model.lifecycle_finished);
            for (model.blocks.items, 0..) |block, index| {
                try std.testing.expect(block.kind != .notice and block.kind != .turn_summary);
                for (model.blocks.items[index + 1 ..]) |later| try std.testing.expect(!std.mem.eql(u8, block.block_id, later.block_id));
            }
            const checkpoint_after = try session_codec.encodeRecoveryCheckpoint(alloc, active.writable.?.state.recovery_checkpoint.?);
            defer alloc.free(checkpoint_after);
            try std.testing.expectEqualStrings(checkpoint_before, checkpoint_after);
            try std.testing.expectEqual(@as(usize, if (has_committed_turn) 1 else 0), active.writable.?.state.history.len);
        }
        var final_user = checkpoint.user;
        final_user.root_turn_id = checkpoint.turn_id;
        var finished = try types.dupeHistoryTurn(alloc, .{ .assistant = .{ .user = final_user, .assistant = @constCast("Final answer"), .execution = checkpoint.execution } });
        defer types.freeHistoryTurn(alloc, finished);
        try active.writable.?.prepareHistoryTurnForCommit(alloc, &finished);
        _ = try active.writable.?.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = finished,
        } }, 40);
        try project(alloc, &active, &model, true);
        try std.testing.expect(active.writable.?.state.recovery_checkpoint == null);
        try std.testing.expectEqual(pending_start + 4, model.blocks.items.len);
        try std.testing.expectEqualStrings(prompt_id, model.blocks.items[pending_start].block_id);
        try std.testing.expectEqualStrings(tool_id, model.blocks.items[pending_start + 1].block_id);
        try std.testing.expectEqualStrings("Final answer", model.blocks.items[pending_start + 2].text.?.literal);
        try std.testing.expectEqualStrings("queued-card", model.blocks.items[pending_start + 3].block_id);
    }
}
