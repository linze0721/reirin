const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const model_provider = @import("../config/model_provider.zig");
const session = @import("session.zig");
const session_child_store = @import("session_child_store.zig");
const session_codec = @import("session_codec.zig");
const types = @import("../shared/types.zig");
const session_event = @import("session_event.zig");
const history_snapshot = @import("history_snapshot.zig");
const session_tree = @import("session_tree.zig");
const session_layout = @import("session_layout.zig");
const session_replay = @import("session_replay.zig");
const session_display_metadata = @import("session_display_metadata.zig");
const discovery_projection = @import("session_discovery_projection.zig");
const result_store = @import("result_store.zig");
const session_usage = @import("session_usage.zig");
const session_usage_sidecar = @import("session_usage_sidecar.zig");
const session_user_meta = @import("session_user_meta.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");

const Allocator = std.mem.Allocator;
const Identifier = session_event.Identifier;
const private_dir_permissions = io_mod.private_dir_permissions;
const private_file_permissions = io_mod.private_file_permissions;
const lock_deadline_ms: u64 = 2000;
const events_file = "events.jsonl";
const manifest_file = "session.json";
const permission_state_file = "permissions.json";
const recovery_checkpoint_file = "recovery.json";
/// Written when resume suppresses a checkpoint's auto-continue after an
/// unclean exit. Cleared with the checkpoint so suppression stays sticky
/// until the user resolves the turn instead of re-arming after a clean quit.
const recovery_asked_file = "recovery.asked";
/// Liveness marker naming the live writable owner; also consulted by
/// session_store.only_unpublished_creation, which ignores it.
pub const owner_live_file = "owner.live";
const session_lock_file = "session.lock";

const ConversationProgress = struct {
    point: types.ContextHistoryCut = .{},
    pending: usize = 0,
    coverage: u64 = 0,
    reached: bool = false,
    pending_assistant: ?struct { seq: u64, has_replay: bool } = null,
    /// Audit events already written at the current model-step boundary.
    cot_reviews: usize = 0,

    fn observe(self: *ConversationProgress, seq: u64, event: session_event.ConversationEvent, cut: ?types.ContextHistoryCut) !void {
        if (event == .cot_review) {
            self.cot_reviews += 1;
            return;
        }
        if (self.pending_assistant) |assistant| {
            const standalone = switch (event) {
                .assistant, .context_checkpoint, .interrupted => true,
                .steering => assistant.has_replay,
                else => false,
            };
            if (standalone) {
                self.point.tool_steps += 1;
                self.cot_reviews = 0;
                if (cut) |target| if (!self.reached and std.meta.eql(self.point, target)) {
                    self.coverage = assistant.seq;
                    self.reached = true;
                };
            }
            self.pending_assistant = null;
        }
        if (cut) |target| if (std.meta.eql(self.point, target) and self.pending == 0) {
            self.reached = true;
        };
        switch (event) {
            .assistant => |value| {
                if (value.standalone_response) {
                    self.point.tool_steps += 1;
                    self.cot_reviews = 0;
                } else if (value.text.len > 0 or value.provider_replay != null) {
                    self.pending_assistant = .{ .seq = seq, .has_replay = value.provider_replay != null };
                }
            },
            .tool_call => self.pending += 1,
            .tool_result => {
                if (self.pending == 0) return error.InvalidConversationFrame;
                self.pending -= 1;
                if (self.pending == 0) {
                    self.point.tool_steps += 1;
                    self.cot_reviews = 0;
                }
            },
            .steering => self.point.steering += 1,
            .turn_completed, .interrupted => {
                self.point.turns += 1;
                self.point.tool_steps = 0;
                self.point.steering = 0;
                self.pending = 0;
                self.cot_reviews = 0;
            },
            else => {},
        }
        if (cut) |target| {
            if (!self.reached and std.meta.eql(self.point, target) and self.pending == 0) {
                self.coverage = seq;
                self.reached = true;
            }
        }
    }
};

pub const ConversationWriter = struct {
    alloc: Allocator,
    file: std.Io.File,
    // Borrowed directory; the owning LoadedWritableSession closes it after us.
    tree_dir: ?io_mod.VerifiedDir = null,
    // Borrowed directory receiving user metadata sidecars (session_user_meta)
    // so frames keep main's strict shape. Null keeps metadata inline.
    meta_dir: ?io_mod.VerifiedDir = null,
    stripped: std.ArrayList(session_event.ConversationEvent) = .empty,
    tree_revision: u64 = 0,
    committed_bytes: u64 = 0,
    last_seq: u64 = 0,
    latest_checkpoint_coverage: u64 = 0,
    turn_open: bool = false,
    discovery: discovery_projection.Progress = .{},
    // Exact progress after the latest checkpoint's covered prefix. A null
    // value preserves scanContext's error for a cut inside a completed tool
    // batch; a later checkpoint can replace that invalid context suffix.
    progress: ?ConversationProgress = .{},
    pending_tool_calls: std.ArrayList(session_event.PendingToolCall) = .empty,
    pending_tool_call_index: std.StringHashMapUnmanaged(usize) = .empty,
    failure: ?error{ SessionWriterChanged, SessionPersistenceUncertain, SessionCommitFailed } = null,
    test_sync_ops: if (builtin.is_test) io_mod.DurableOps else void = if (builtin.is_test) .{} else {},

    /// Takes ownership of `file` only on success.
    pub fn init(alloc: Allocator, file: std.Io.File) !ConversationWriter {
        return initWithReplayScan(alloc, file, null, null, null);
    }

    fn initWithReplayScan(
        alloc: Allocator,
        file: std.Io.File,
        replay_scan: ?*ConversationReplayScan,
        source: ?*HistoryFrameSource,
        snapshot_tee: ?*history_snapshot.Writer,
    ) !ConversationWriter {
        const length = try file.length(io_mod.getIo());
        var writer = ConversationWriter{ .alloc = alloc, .file = file };
        errdefer {
            writer.clearPendingToolCalls();
            writer.pending_tool_calls.deinit(alloc);
            writer.pending_tool_call_index.deinit(alloc);
        }
        var log_source = HistoryFrameSource{ .log_file = file, .log_length = length };
        const frames = source orelse &log_source;
        if (source == null) frames.reset();
        var frame_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(frame_arena);
        var offset: u64 = 0;
        var open_turn_offset: ?u64 = null;
        var open_turn_prior_seq: u64 = 0;
        var open_turn_progress: ?ConversationProgress = .{};
        var progress_needs_replay = false;
        var open_turn_progress_needs_replay = false;
        var open_turn_snapshot_len: ?u64 = null;
        var checkpointed_turn = false;
        while (true) {
            const frame = frames.next(frame_arena.allocator()) catch |err| switch (err) {
                error.TruncatedEventFrame => {
                    if (frames.immutable_log) return error.InvalidSessionTree;
                    try file.setLength(io_mod.getIo(), offset);
                    try io_mod.syncFile(file);
                    writer.committed_bytes = offset;
                    break;
                },
                else => return err,
            } orelse break;
            const envelope = frame.envelope;
            try session_event.validateConversationTransition(.{
                .last_seq = writer.last_seq,
                .latest_checkpoint_coverage = writer.latest_checkpoint_coverage,
                .pending_tool_calls = writer.pending_tool_calls.items,
                .pending_tool_call_index = &writer.pending_tool_call_index,
            }, envelope);
            switch (envelope.event) {
                .user => {
                    if (open_turn_offset != null) return error.InvalidConversationFrame;
                    open_turn_offset = frame.log_offset;
                    open_turn_prior_seq = writer.last_seq;
                    open_turn_progress = writer.progress;
                    open_turn_progress_needs_replay = progress_needs_replay;
                    // Cache position of this open turn's first frame: the
                    // truncation mirror for an unfinished tail turn. Frames
                    // served from a verified prefix point at their own offset;
                    // frames teed now point at the writer's pre-append length.
                    open_turn_snapshot_len = frames.last_frame_snapshot_file_offset orelse
                        if (snapshot_tee) |tee| tee.len else null;
                },
                .turn_completed, .interrupted => {
                    if (open_turn_offset == null) return error.InvalidConversationFrame;
                    open_turn_offset = null;
                    open_turn_snapshot_len = null;
                    checkpointed_turn = false;
                },
                .context_checkpoint => if (open_turn_offset != null) {
                    open_turn_offset = frame.nextOffset();
                    open_turn_prior_seq = envelope.seq;
                    checkpointed_turn = true;
                },
                .assistant, .tool_call, .tool_result, .steering, .cot_review => if (open_turn_offset == null) {
                    return error.InvalidConversationFrame;
                },
            }
            // Rebase at most once after replay has found the final retained
            // boundary. Rebuilding at each old partial checkpoint would make
            // opening a frequently compacted conversation quadratic.
            if (envelope.event == .context_checkpoint) {
                const coverage = envelope.event.context_checkpoint.covers_through_seq;
                if (coverage != writer.latest_checkpoint_coverage) {
                    progress_needs_replay = coverage != writer.last_seq;
                    if (!progress_needs_replay) writer.progress = .{ .coverage = coverage };
                }
            }
            if (!progress_needs_replay) observeProgress(&writer.progress, envelope.seq, envelope.event);
            try writer.applyReplayedEvent(envelope.seq, envelope.event);
            writer.discovery.observe(envelope.event);
            if (envelope.event == .context_checkpoint and open_turn_offset != null) {
                open_turn_progress = writer.progress;
                open_turn_progress_needs_replay = progress_needs_replay;
            }
            if (replay_scan) |scan| try scan.observe(frame.log_offset, envelope.seq, envelope.event);
            // Tee only frames read from the log. Cache-sourced frames are
            // already in the cache; re-appending them would duplicate it.
            if (snapshot_tee) |tee| {
                if (frames.last_frame_snapshot_file_offset == null) tee.append(envelope, frame.log_offset, frame.log_bytes, frame.line_crc);
            }
            offset = frame.nextOffset();
            writer.committed_bytes = offset;
            _ = frame_arena.reset(.retain_capacity);
        }
        if (open_turn_offset) |truncate_from| {
            telemetry.event(.warn, "session", "conversation_unfinished_turn_discarded", .{}, "offset={d} bytes={d}", .{ truncate_from, writer.committed_bytes - truncate_from });
            if (frames.immutable_log) {
                if (truncate_from != writer.committed_bytes) return error.InvalidSessionTree;
            } else {
                try file.setLength(io_mod.getIo(), truncate_from);
                try io_mod.syncFile(file);
            }
            writer.clearPendingToolCalls();
            writer.committed_bytes = truncate_from;
            writer.last_seq = open_turn_prior_seq;
            writer.turn_open = checkpointed_turn;
            if (!writer.turn_open) writer.discovery.discardOpenTurn();
            writer.progress = open_turn_progress;
            progress_needs_replay = open_turn_progress_needs_replay;
            if (replay_scan) |scan| {
                scan.last_seq = writer.last_seq;
                if (!writer.turn_open) scan.active_user_offset = null;
            }
            // The open turn's frames were already mirrored into the cache;
            // truncate the cache to the same logical point.
            if (snapshot_tee) |tee| {
                if (open_turn_snapshot_len) |snapshot_len| tee.truncateTo(snapshot_len);
            }
        }
        if (progress_needs_replay) {
            writer.progress = blk: {
                var progress: ConversationProgress = .{};
                writer.scanContext(alloc, &progress, null) catch |err| switch (err) {
                    error.InvalidConversationFrame => break :blk null,
                    else => return err,
                };
                break :blk progress;
            };
        }
        return writer;
    }

    pub fn deinit(self: *ConversationWriter) void {
        self.clearPendingToolCalls();
        self.pending_tool_calls.deinit(self.alloc);
        self.pending_tool_call_index.deinit(self.alloc);
        self.stripped.deinit(self.alloc);
        self.file.close(io_mod.getIo());
        self.* = undefined;
    }

    pub fn append(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        event: session_event.ConversationEvent,
    ) !u64 {
        if (self.failure) |err| return err;
        const seq = std.math.add(u64, self.last_seq, 1) catch
            return error.ConversationSequenceOverflow;
        const stored = try self.stripUserMetadata(alloc, timestamp_ms, &.{event});
        const envelope = session_event.ConversationEnvelope{
            .seq = seq,
            .timestamp_ms = timestamp_ms,
            .event = stored[0],
        };
        try session_event.validateConversationTransition(.{
            .last_seq = self.last_seq,
            .latest_checkpoint_coverage = self.latest_checkpoint_coverage,
            .pending_tool_calls = self.pending_tool_calls.items,
            .pending_tool_call_index = &self.pending_tool_call_index,
        }, envelope);
        const turn_open = try nextConversationTurnOpen(self.turn_open, event);

        var owned_pending: ?session_event.PendingToolCall = null;
        errdefer if (owned_pending) |pending| {
            mem_utils.free(self.alloc, @constCast(pending.call_id));
            mem_utils.free(self.alloc, @constCast(pending.tool_name));
        };
        const completed_index: ?usize = switch (event) {
            .tool_call => |call| blk: {
                try self.pending_tool_calls.ensureUnusedCapacity(self.alloc, 1);
                try self.pending_tool_call_index.ensureUnusedCapacity(self.alloc, 1);
                const call_id = try mem_utils.dupe(self.alloc, call.call_id);
                errdefer mem_utils.free(self.alloc, call_id);
                const tool_name = try mem_utils.dupe(self.alloc, call.tool_name);
                owned_pending = .{
                    .call_id = call_id,
                    .tool_name = tool_name,
                    .seq = seq,
                };
                break :blk null;
            },
            .tool_result => |result| self.pending_tool_call_index.get(result.call_id),
            else => null,
        };

        const frame = try session_event.encodeConversationFrame(alloc, envelope);
        defer mem_utils.free(alloc, frame);
        const progress = try self.progressAfter(alloc, &.{event});
        try self.writePrepared(frame);
        self.last_seq = seq;
        self.turn_open = turn_open;
        self.progress = progress;

        if (owned_pending) |pending| {
            self.pending_tool_call_index.putAssumeCapacity(pending.call_id, self.pending_tool_calls.items.len);
            self.pending_tool_calls.appendAssumeCapacity(pending);
            owned_pending = null;
        }
        if (completed_index) |index| {
            const completed = removeIndexedPending(&self.pending_tool_calls, &self.pending_tool_call_index, index);
            mem_utils.free(self.alloc, @constCast(completed.call_id));
            mem_utils.free(self.alloc, @constCast(completed.tool_name));
        }
        if (event == .interrupted) self.clearPendingToolCalls();
        if (event == .context_checkpoint) {
            self.latest_checkpoint_coverage = event.context_checkpoint.covers_through_seq;
        }
        self.discovery.observe(event);
        if (!self.turn_open or event == .context_checkpoint) self.refreshDiscoveryProjection(alloc);
        return seq;
    }

    pub fn pendingToolCallCount(self: *const ConversationWriter) usize {
        return self.pending_tool_calls.items.len;
    }

    pub fn appendHistoryTurn(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        turn: types.HistoryTurn,
    ) !void {
        if (turn == .compacted_summary) {
            const frames = try projectCheckpointFrameLocators(alloc, turn.compacted_summary.frames);
            defer types.freeImageAttachmentSlice(alloc, frames);
            _ = try self.append(alloc, timestamp_ms, .{
                .context_checkpoint = .{
                    .covers_through_seq = self.last_seq,
                    .summary = turn.compacted_summary.summary,
                    .frames = frames,
                    .snapcompact_archive = turn.compacted_summary.snapcompact_archive,
                },
            });
            return;
        }

        try self.appendTurnBatch(alloc, timestamp_ms, turn, null);
    }

    /// `summary.frames` must already be session image locators.
    fn appendContextCompaction(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        summary: types.CompactedSummaryHistoryTurn,
        prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        const checkpoint: session_event.ConversationCheckpoint = .{
            .covers_through_seq = 0,
            .summary = summary.summary,
            .frames = summary.frames,
            .snapcompact_archive = summary.snapcompact_archive,
        };
        if (prefix) |entry| {
            if (entry.assistant.len != 0) return error.InvalidConversationEvent;
            try self.appendTurnBatchWithCut(alloc, timestamp_ms, .{ .assistant = entry }, checkpoint, retained_from);
        } else {
            var covered = checkpoint;
            covered.covers_through_seq = if (retained_from) |cut| try self.contextCoverage(alloc, cut, &.{}) else self.last_seq;
            _ = try self.append(alloc, timestamp_ms, .{ .context_checkpoint = covered });
        }
    }

    fn appendTurnBatch(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        turn: types.HistoryTurn,
        checkpoint: ?session_event.ConversationCheckpoint,
    ) !void {
        return self.appendTurnBatchWithCut(alloc, timestamp_ms, turn, checkpoint, null);
    }

    fn appendTurnBatchWithCut(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        turn: types.HistoryTurn,
        checkpoint: ?session_event.ConversationCheckpoint,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(arena);
        const unwritten = if (self.turn_open) try self.unwrittenOpenTurnSuffix(arena.allocator(), turn) else turn;
        var events: std.ArrayList(session_event.ConversationEvent) = .empty;
        defer events.deinit(alloc);
        try session_event.appendHistoryTurnConversationEvents(alloc, &events, unwritten);
        const start: usize = if (self.turn_open) 1 else 0;
        if (checkpoint) |value| {
            _ = events.pop();
            var covered = value;
            covered.covers_through_seq = if (retained_from) |cut|
                try self.contextCoverage(alloc, cut, events.items[start..])
            else
                std.math.add(u64, self.last_seq, events.items.len - start) catch
                    return error.ConversationSequenceOverflow;
            try events.append(alloc, .{ .context_checkpoint = covered });
        }
        var projected_images: ?[]types.ImageAttachment = null;
        defer if (projected_images) |images| {
            types.freeImageAttachmentSlice(alloc, images);
        };
        for (events.items[start..]) |*event| switch (event.*) {
            .user => |*user| {
                if (user.images.len == 0) continue;
                const images = try types.dupeImageAttachmentSlice(alloc, user.images);
                projectConversationImageLocators(alloc, images) catch |err| {
                    types.freeImageAttachmentSlice(alloc, images);
                    return err;
                };
                user.images = images;
                projected_images = images;
            },
            else => {},
        };
        try self.appendBatch(alloc, timestamp_ms, events.items[start..]);
    }

    /// A checkpoint can have already committed the recent execution prefix.
    /// Finalization supplies that prefix for model history; only the
    /// not-yet-written suffix of the open turn reaches the conversation log.
    fn unwrittenOpenTurnSuffix(self: *const ConversationWriter, arena: Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
        const progress = self.progress orelse return error.InvalidConversationFrame;
        const view = try session.contextHistoryRange(arena, &.{turn}, .{
            .tool_steps = progress.point.tool_steps,
            .steering = progress.point.steering,
        }, null);
        if (view.len != 1) return error.InvalidConversationEvent;
        const execution = switch (view[0]) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => unreachable,
        };
        if (progress.cot_reviews > execution.cot_reviews.len) return error.InvalidConversationEvent;
        execution.cot_reviews = execution.cot_reviews[progress.cot_reviews..];
        return view[0];
    }

    /// Rejects a recovery checkpoint whose execution no longer extends what
    /// the open turn already committed, before any provider request.
    pub fn validateOpenTurnCheckpoint(self: *const ConversationWriter, alloc: Allocator, checkpoint: session_codec.RecoveryCheckpoint) !void {
        if (!self.turn_open) return;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(arena);
        _ = try self.unwrittenOpenTurnSuffix(arena.allocator(), checkpoint.interruptedTurn());
    }

    fn scanContext(self: *ConversationWriter, alloc: Allocator, progress: *ConversationProgress, cut: ?types.ContextHistoryCut) !void {
        try self.scanContextAfter(alloc, progress, self.latest_checkpoint_coverage, cut);
    }

    fn scanContextAfter(self: *ConversationWriter, alloc: Allocator, progress: *ConversationProgress, coverage: u64, cut: ?types.ContextHistoryCut) !void {
        progress.coverage = coverage;
        var offset: u64 = 0;
        var buffer: [8192]u8 = undefined;
        var reader = self.file.reader(io_mod.getIo(), &buffer);
        while (offset < self.committed_bytes) {
            const line = try session_replay.readBufferedLine(alloc, &reader, self.committed_bytes, null) orelse break;
            defer mem_utils.free(alloc, line.bytes);
            var decoded = try session_event.decodeConversationFrame(alloc, line.bytes);
            defer decoded.deinit();
            if (decoded.value.seq > coverage) {
                try progress.observe(decoded.value.seq, decoded.value.event, cut);
            }
            offset = line.next_offset;
        }
    }

    fn contextCoverage(self: *ConversationWriter, alloc: Allocator, cut: types.ContextHistoryCut, upcoming: []const session_event.ConversationEvent) !u64 {
        var progress: ConversationProgress = .{};
        try self.scanContext(alloc, &progress, cut);
        for (upcoming, 0..) |event, index| {
            const seq = std.math.add(u64, self.last_seq, index + 1) catch return error.ConversationSequenceOverflow;
            try progress.observe(seq, event, cut);
        }
        if (!progress.reached and !std.meta.eql(cut, types.ContextHistoryCut{})) return error.InvalidContextHistoryStart;
        return progress.coverage;
    }

    pub fn readAllForTest(self: *const ConversationWriter, alloc: Allocator) ![]u8 {
        const size = std.math.cast(usize, self.committed_bytes) orelse
            return error.ConversationTooLarge;
        const bytes = try alloc.alloc(u8, size);
        errdefer mem_utils.free(alloc, bytes);
        const count = try self.file.readPositionalAll(io_mod.getIo(), bytes, 0);
        if (count != size) return error.TruncatedConversation;
        return bytes;
    }

    fn removeIndexedPending(
        pending: *std.ArrayList(session_event.PendingToolCall),
        index: *std.StringHashMapUnmanaged(usize),
        position: usize,
    ) session_event.PendingToolCall {
        const removed = pending.swapRemove(position);
        const found = index.remove(removed.call_id);
        std.debug.assert(found);
        if (position < pending.items.len) index.getPtr(pending.items[position].call_id).?.* = position;
        return removed;
    }

    /// Prepare before persistence, then publish with the sequence and pending
    /// calls. Normal appends only observe new events. Coverage changes cannot
    /// subtract counters: they may remove a user, assistant lookahead, or part
    /// of a turn. Only that case replays the retained suffix from zero.
    fn progressAfter(self: *ConversationWriter, alloc: Allocator, events: []const session_event.ConversationEvent) !?ConversationProgress {
        var progress = self.progress;
        var coverage = self.latest_checkpoint_coverage;
        for (events, 0..) |event, index| {
            if (event == .context_checkpoint and event.context_checkpoint.covers_through_seq != coverage) {
                coverage = event.context_checkpoint.covers_through_seq;
                progress = .{ .coverage = coverage };
                if (coverage < self.last_seq) {
                    self.scanContextAfter(alloc, &progress.?, coverage, null) catch |err| switch (err) {
                        error.InvalidConversationFrame => progress = null,
                        else => return err,
                    };
                }
                for (events[0..index], 0..) |prior, prior_index| {
                    const seq = std.math.add(u64, self.last_seq, prior_index + 1) catch return error.ConversationSequenceOverflow;
                    if (seq > coverage) observeProgress(&progress, seq, prior);
                }
            }
            const seq = std.math.add(u64, self.last_seq, index + 1) catch return error.ConversationSequenceOverflow;
            observeProgress(&progress, seq, event);
        }
        return progress;
    }

    fn observeProgress(progress: *?ConversationProgress, seq: u64, event: session_event.ConversationEvent) void {
        if (progress.*) |*value| value.observe(seq, event, null) catch |err| {
            telemetry.log(.warn, "session", .{}, "conversation progress observation failed err={s}", .{@errorName(err)});
            progress.* = null;
        };
    }

    fn appendBatch(
        self: *ConversationWriter,
        alloc: Allocator,
        timestamp_ms: i64,
        events: []const session_event.ConversationEvent,
    ) !void {
        if (self.failure) |err| return err;
        if (events.len == 0) return;
        if (self.pending_tool_calls.items.len != 0) return error.UnresolvedToolCall;

        var pending: std.ArrayList(session_event.PendingToolCall) = .empty;
        defer pending.deinit(alloc);
        var pending_index: std.StringHashMapUnmanaged(usize) = .empty;
        defer pending_index.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        var seq = self.last_seq;
        var checkpoint_coverage = self.latest_checkpoint_coverage;
        var turn_open = self.turn_open;
        const stored = try self.stripUserMetadata(alloc, timestamp_ms, events);
        for (stored) |event| {
            seq = std.math.add(u64, seq, 1) catch
                return error.ConversationSequenceOverflow;
            const envelope = session_event.ConversationEnvelope{
                .seq = seq,
                .timestamp_ms = session_event.conversationEventTimestamp(event) orelse timestamp_ms,
                .event = event,
            };
            try session_event.validateConversationTransition(.{
                .last_seq = seq - 1,
                .latest_checkpoint_coverage = checkpoint_coverage,
                .pending_tool_calls = pending.items,
                .pending_tool_call_index = &pending_index,
            }, envelope);
            turn_open = try nextConversationTurnOpen(turn_open, event);
            switch (event) {
                .tool_call => |call| {
                    try pending_index.put(alloc, call.call_id, pending.items.len);
                    try pending.append(alloc, .{
                        .call_id = call.call_id,
                        .tool_name = call.tool_name,
                        .seq = seq,
                    });
                },
                .tool_result => |result| {
                    _ = removeIndexedPending(&pending, &pending_index, pending_index.get(result.call_id).?);
                },
                .interrupted => {
                    pending.clearRetainingCapacity();
                    pending_index.clearRetainingCapacity();
                },
                .context_checkpoint => |checkpoint| checkpoint_coverage =
                    checkpoint.covers_through_seq,
                else => {},
            }
            try session_event.appendConversationFrame(&out, envelope);
        }
        if (pending.items.len != 0) return error.UnresolvedToolCall;
        const progress = try self.progressAfter(alloc, events);
        try self.writePrepared(out.written());
        self.last_seq = seq;
        self.latest_checkpoint_coverage = checkpoint_coverage;
        self.turn_open = turn_open;
        self.progress = progress;
        for (events) |event| self.discovery.observe(event);
        self.refreshDiscoveryProjection(alloc);
    }

    fn refreshDiscoveryProjection(self: *ConversationWriter, alloc: Allocator) void {
        const dir = if (self.tree_dir) |*dir| dir else return;
        const revision = if (self.tree_revision == 0) null else self.tree_revision;
        self.discovery.save(alloc, dir, self.file, revision, self.committed_bytes, self.last_seq) catch |err| {
            telemetry.log(.warn, "session", .{}, "discovery projection not updated err={s}", .{@errorName(err)});
        };
    }

    /// Moves branch-only user metadata into the session's sidecar before the
    /// frame is published, so the log keeps main's strict record shape. The
    /// returned events borrow `events` and live until the next call.
    fn stripUserMetadata(self: *ConversationWriter, alloc: Allocator, timestamp_ms: i64, events: []const session_event.ConversationEvent) ![]const session_event.ConversationEvent {
        const dir = if (self.meta_dir) |*value| value else return events;
        var pending: std.ArrayList(session_user_meta.Pending) = .empty;
        defer pending.deinit(alloc);
        for (events) |event| if (event == .user) {
            const fields: session_user_meta.Fields = .{ .skills = event.user.skills, .presentation_id = event.user.presentation_id, .root_turn_id = event.user.root_turn_id };
            if (!fields.isEmpty()) try pending.append(alloc, .{ .timestamp_ms = session_event.conversationEventTimestamp(event) orelse timestamp_ms, .text = event.user.text, .fields = fields });
        };
        if (pending.items.len == 0) return events;
        try session_user_meta.appendUsers(alloc, dir, pending.items);
        self.stripped.clearRetainingCapacity();
        try self.stripped.appendSlice(self.alloc, events);
        for (self.stripped.items) |*event| if (event.* == .user) {
            event.user.skills = &.{};
            event.user.presentation_id = null;
            event.user.root_turn_id = null;
        };
        return self.stripped.items;
    }

    fn writePrepared(self: *ConversationWriter, bytes: []const u8) !void {
        if (self.failure) |err| return err;
        if (self.tree_dir) |*dir| {
            if (try session_tree.revision(dir)) |revision| {
                if (revision != self.tree_revision) return error.SessionTreeRevisionConflict;
                var tree = try session_tree.Tree.load(self.alloc, dir);
                defer tree.deinit();
                var publication = tree.prepare_append(self.alloc, dir, .{
                    .file = self.file,
                    .revision = self.tree_revision,
                    .committed_bytes = self.committed_bytes,
                    .last_seq = self.last_seq,
                }, bytes) catch |err| {
                    if (err == error.DurableReplacePostRenameFailed) self.failure = error.SessionPersistenceUncertain;
                    return err;
                };
                defer publication.deinit();
                publication.commit(self.alloc) catch |err| {
                    if (err == error.DurableReplacePostRenameFailed) self.failure = error.SessionPersistenceUncertain;
                    return err;
                };
                const replacement = session_tree.open_events(dir, .read_write) catch |err| {
                    telemetry.log(.err, "session", .{}, "conversation published tree open failed err={s}", .{@errorName(err)});
                    self.failure = error.SessionPersistenceUncertain;
                    return error.SessionPersistenceUncertain;
                };
                const length = replacement.length(io_mod.getIo()) catch |err| {
                    telemetry.log(.err, "session", .{}, "conversation published tree length failed err={s}", .{@errorName(err)});
                    replacement.close(io_mod.getIo());
                    self.failure = error.SessionPersistenceUncertain;
                    return error.SessionPersistenceUncertain;
                };
                self.file.close(io_mod.getIo());
                self.file = replacement;
                self.tree_revision = publication.next_revision;
                self.committed_bytes = length;
                return;
            }
        }
        const next_bytes = std.math.add(u64, self.committed_bytes, bytes.len) catch
            return error.ConversationSizeOverflow;
        if (try self.file.length(io_mod.getIo()) != self.committed_bytes) {
            self.failure = error.SessionWriterChanged;
            telemetry.log(.err, "session", .{}, "conversation writer changed outside ownership offset={d}", .{self.committed_bytes});
            return error.SessionWriterChanged;
        }
        self.file.writePositionalAll(io_mod.getIo(), bytes, self.committed_bytes) catch |err| {
            return self.rollbackAppend(err);
        };
        self.syncAppend() catch |err| return self.rollbackAppend(err);
        self.committed_bytes = next_bytes;
    }

    fn syncAppend(self: *ConversationWriter) !void {
        if (comptime builtin.is_test) {
            return self.test_sync_ops.sync_file(self.test_sync_ops.ctx, self.file);
        }
        try io_mod.syncFile(self.file);
    }

    fn rollbackAppend(self: *ConversationWriter, original: anyerror) anyerror {
        self.failure = error.SessionPersistenceUncertain;
        self.file.setLength(io_mod.getIo(), self.committed_bytes) catch |err| {
            telemetry.log(.err, "session", .{}, "conversation append rollback failed offset={d} append_err={s} rollback_err={s}", .{ self.committed_bytes, @errorName(original), @errorName(err) });
            return error.SessionPersistenceUncertain;
        };
        self.syncAppend() catch |err| {
            telemetry.log(.err, "session", .{}, "conversation append rollback sync failed offset={d} append_err={s} rollback_err={s}", .{ self.committed_bytes, @errorName(original), @errorName(err) });
            return error.SessionPersistenceUncertain;
        };
        self.failure = null;
        telemetry.log(.info, "session", .{}, "conversation append rolled back offset={d} err={s}", .{ self.committed_bytes, @errorName(original) });
        return original;
    }

    fn clearPendingToolCalls(self: *ConversationWriter) void {
        for (self.pending_tool_calls.items) |pending| {
            mem_utils.free(self.alloc, @constCast(pending.call_id));
            mem_utils.free(self.alloc, @constCast(pending.tool_name));
        }
        self.pending_tool_calls.clearRetainingCapacity();
        self.pending_tool_call_index.clearRetainingCapacity();
    }

    fn applyReplayedEvent(
        self: *ConversationWriter,
        seq: u64,
        event: session_event.ConversationEvent,
    ) !void {
        const turn_open = try nextConversationTurnOpen(self.turn_open, event);
        switch (event) {
            .tool_call => |call| {
                try self.pending_tool_calls.ensureUnusedCapacity(self.alloc, 1);
                try self.pending_tool_call_index.ensureUnusedCapacity(self.alloc, 1);
                const call_id = try mem_utils.dupe(self.alloc, call.call_id);
                errdefer mem_utils.free(self.alloc, call_id);
                const tool_name = try mem_utils.dupe(self.alloc, call.tool_name);
                errdefer mem_utils.free(self.alloc, tool_name);
                self.pending_tool_call_index.putAssumeCapacity(call_id, self.pending_tool_calls.items.len);
                self.pending_tool_calls.appendAssumeCapacity(.{
                    .call_id = call_id,
                    .tool_name = tool_name,
                    .seq = seq,
                });
            },
            .tool_result => |result| {
                const index = self.pending_tool_call_index.get(result.call_id) orelse
                    return error.OrphanToolResult;
                const completed = removeIndexedPending(&self.pending_tool_calls, &self.pending_tool_call_index, index);
                mem_utils.free(self.alloc, @constCast(completed.call_id));
                mem_utils.free(self.alloc, @constCast(completed.tool_name));
            },
            .context_checkpoint => |checkpoint| {
                self.latest_checkpoint_coverage = checkpoint.covers_through_seq;
            },
            .interrupted => self.clearPendingToolCalls(),
            .user, .assistant, .steering, .cot_review, .turn_completed => {},
        }
        self.last_seq = seq;
        self.turn_open = turn_open;
    }
};

fn nextConversationTurnOpen(open: bool, event: session_event.ConversationEvent) !bool {
    return switch (event) {
        .user => if (open) error.InvalidConversationFrame else true,
        .turn_completed, .interrupted => if (open) false else error.InvalidConversationFrame,
        .assistant, .tool_call, .tool_result, .steering, .cot_review => if (open) true else error.InvalidConversationFrame,
        .context_checkpoint => open,
    };
}

fn createConversationStorage(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    metadata: session_codec.SessionMetadata,
) !ConversationWriter {
    const metadata_bytes = try session_codec.encodeSessionMetadata(alloc, metadata);
    defer mem_utils.free(alloc, metadata_bytes);
    try io_mod.durableReplaceVerified(alloc, dir, manifest_file, metadata_bytes);
    errdefer {
        dir.dir.deleteFile(io_mod.getIo(), manifest_file) catch {};
        io_mod.syncVerifiedDir(dir.dir) catch {};
    }

    const file = createManagedFile(dir, events_file) catch |err| switch (err) {
        error.PathAlreadyExists => return error.SessionAlreadyExists,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    // Fresh sessions keep the minimal durable footprint; the replay cache is
    // built lazily by the first writable resume (see openConversationWritableSession).
    return ConversationWriter.init(alloc, file);
}

fn writeConversationMetadata(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    state: session_codec.DurableSessionState,
) !void {
    const existing = readManagedFileAlloc(
        alloc,
        dir,
        manifest_file,
        session_codec.max_session_metadata_bytes,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |bytes| mem_utils.free(alloc, bytes);
    var decoded = if (existing) |bytes|
        try session_codec.decodeSessionMetadata(alloc, bytes)
    else
        null;
    defer if (decoded) |*metadata| metadata.deinit();
    const bytes = try encodeConversationMetadataWithTitle(
        alloc,
        state,
        if (decoded) |metadata| metadata.value.title else null,
        if (decoded) |metadata| metadata.value.conversation_tree else false,
    );
    defer mem_utils.free(alloc, bytes);
    try io_mod.durableReplaceVerified(alloc, dir, manifest_file, bytes);
}

fn encodeConversationMetadataWithTitle(
    alloc: Allocator,
    state: session_codec.DurableSessionState,
    title: ?[]const u8,
    conversation_tree: bool,
) ![]u8 {
    return session_codec.encodeSessionMetadata(alloc, .{
        .id = state.id,
        .origin_workspace_root = state.origin_workspace_root,
        .workspace_root = state.workspace_root,
        .created_at_ms = state.created_at_ms,
        .updated_at_ms = state.updated_at_ms,
        .conversation_language = state.conversation_language.view(),
        .provider = state.preferences.provider,
        .model = state.preferences.model,
        .effort = state.preferences.effort.label(),
        .fast_mode = state.preferences.fast_mode,
        .title = title,
        .subagent_child = state.subagent_child,
        .conversation_tree = conversation_tree,
    });
}

fn writeConversationControlState(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    state: session_codec.DurableSessionState,
    conversation_seq: u64,
) !void {
    const permission_bytes = try session_codec.encodePermissionState(
        alloc,
        state.permission_state,
    );
    defer mem_utils.free(alloc, permission_bytes);
    try io_mod.durableReplaceVerified(
        alloc,
        dir,
        permission_state_file,
        permission_bytes,
    );
    if (state.usage) |usage| {
        try session_usage_sidecar.write(alloc, dir, state.id, usage);
    }
    try writeConversationRecoveryState(alloc, dir, state.recovery_checkpoint, conversation_seq, .{});
}

fn encodeBoundRecoveryCheckpoint(
    alloc: Allocator,
    conversation_seq: u64,
    checkpoint: session_codec.RecoveryCheckpoint,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.print("{{\"conversation_seq\":{d},\"checkpoint\":", .{conversation_seq});
    const checkpoint_start = out.written().len;
    try session_codec.writeRecoveryCheckpoint(&out.writer, checkpoint);
    if (out.written().len - checkpoint_start > session_codec.max_recovery_checkpoint_bytes) {
        return error.RecoveryCheckpointTooLarge;
    }
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn writeConversationRecoveryState(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    recovery_checkpoint: ?session_codec.RecoveryCheckpoint,
    conversation_seq: u64,
    replace_ops: io_mod.DurableOps,
) !void {
    if (recovery_checkpoint) |checkpoint| {
        var projection_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(projection_arena);
        const projected = try spillRecoveryCheckpointOutputs(
            projection_arena.allocator(),
            dir,
            checkpoint,
        );
        const split = splitRecoveryMetadata(projected);
        const bound_bytes = encodeBoundRecoveryCheckpoint(
            alloc,
            conversation_seq,
            split.main,
        ) catch |err| switch (err) {
            // The durable checkpoint is a resume aid, not turn-critical
            // state. An oversized checkpoint keeps the previously persisted
            // file and the turn continues; in-memory state still advances.
            error.RecoveryCheckpointTooLarge => {
                telemetry.event(.warn, "session", "recovery_checkpoint_oversized", .{}, "cap_bytes={d}; keeping previous durable checkpoint", .{session_codec.max_recovery_checkpoint_bytes});
                return;
            },
            else => return err,
        };
        defer mem_utils.free(alloc, bound_bytes);
        // The sidecar is bound to this exact checkpoint, so publishing it
        // first can never attach metadata to the checkpoint it replaces.
        session_user_meta.writeRecovery(alloc, dir, conversation_seq, split.main.turn_id, split.main.user.text, split.meta, replace_ops) catch |err| switch (err) {
            error.DurableReplacePreRenameFailed => {
                telemetry.event(.err, "session", "recovery_checkpoint_write_failed", .{}, "err={s}; keeping previous durable checkpoint", .{@errorName(err)});
                return;
            },
            else => return err,
        };
        io_mod.durableReplaceVerifiedWithOps(
            alloc,
            dir,
            recovery_checkpoint_file,
            bound_bytes,
            replace_ops,
        ) catch |err| switch (err) {
            // Like an oversized checkpoint, a failed replace left the previous
            // durable checkpoint untouched. It is a resume aid, so one storage
            // hiccup must not fail the turn; in-memory state still advances.
            error.DurableReplacePreRenameFailed => {
                telemetry.event(.err, "session", "recovery_checkpoint_write_failed", .{}, "err={s}; keeping previous durable checkpoint", .{@errorName(err)});
                return;
            },
            else => return err,
        };
        // A fresh checkpoint is a new recovery state; any prior suppression
        // belonged to the turn it replaces.
        clearRecoveryAsked(dir);
    } else {
        dir.dir.deleteFile(io_mod.getIo(), recovery_checkpoint_file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        clearRecoveryAsked(dir);
        try io_mod.syncVerifiedDir(dir.dir);
        // After the checkpoint is gone an orphaned sidecar is inert.
        try session_user_meta.removeRecovery(dir);
    }
}

/// Admission/outbox transactions must not use the best-effort recovery path.
/// Success here proves that the exact checkpoint and its reminder identities
/// reached durable storage; size and pre-rename failures propagate unchanged.
pub fn writeStrictRecoveryCheckpoint(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    checkpoint: ?session_codec.RecoveryCheckpoint,
    conversation_seq: u64,
    replace_ops: io_mod.DurableOps,
) !void {
    if (checkpoint) |value| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const projected = try spillRecoveryCheckpointOutputs(arena.allocator(), dir, value);
        const split = splitRecoveryMetadata(projected);
        const bound = try encodeBoundRecoveryCheckpoint(alloc, conversation_seq, split.main);
        defer mem_utils.free(alloc, bound);
        try session_user_meta.writeRecovery(alloc, dir, conversation_seq, split.main.turn_id, split.main.user.text, split.meta, replace_ops);
        try io_mod.durableReplaceVerifiedWithOps(alloc, dir, recovery_checkpoint_file, bound, replace_ops);
        clearRecoveryAsked(dir);
    } else {
        try writeConversationRecoveryState(alloc, dir, null, conversation_seq, replace_ops);
    }
}

/// Separates the fields main's strict recovery.json decoder rejects. Both
/// halves borrow `checkpoint`.
fn splitRecoveryMetadata(checkpoint: session_codec.RecoveryCheckpoint) struct { main: session_codec.RecoveryCheckpoint, meta: session_user_meta.Recovery } {
    var main = checkpoint;
    main.user.skills = &.{};
    main.user.presentation_id = null;
    main.user.root_turn_id = null;
    main.skill_ambiguities = &.{};
    main.skill_selection_captured = false;
    return .{ .main = main, .meta = .{
        .user = .{ .skills = checkpoint.user.skills, .presentation_id = checkpoint.user.presentation_id, .root_turn_id = checkpoint.user.root_turn_id },
        .skill_ambiguities = checkpoint.skill_ambiguities,
        .skill_selection_captured = checkpoint.skill_selection_captured,
    } };
}

/// Independent root streams share session artifacts, never the canonical log.
pub fn appendBackgroundHistoryTurn(alloc: Allocator, artifacts: *io_mod.VerifiedDir, writer: *ConversationWriter, turn: types.HistoryTurn, timestamp_ms: i64) !void {
    try appendPersistedHistoryTurn(alloc, artifacts, writer, timestamp_ms, turn);
}

pub fn compactBackgroundHistory(alloc: Allocator, artifacts: *io_mod.VerifiedDir, writer: *ConversationWriter, summary: types.CompactedSummaryHistoryTurn, prefix: ?types.AssistantHistoryTurn, retained_from: ?types.ContextHistoryCut, timestamp_ms: i64) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected: ?types.AssistantHistoryTurn = if (prefix) |value| (try spillHistoryTurnFilePresentations(arena.allocator(), artifacts, .{ .assistant = value })).assistant else null;
    const frames = try persistCheckpointFrames(alloc, artifacts, summary.frames);
    defer types.freeImageAttachmentSlice(alloc, frames);
    var persisted = summary;
    persisted.frames = frames;
    try writer.appendContextCompaction(alloc, timestamp_ms, persisted, projected, retained_from);
}

pub fn loadBackgroundHistory(alloc: Allocator, dir: *io_mod.VerifiedDir) ![]session.HistoryTurn {
    const file = try session_tree.open_events(dir, .read_only);
    defer file.close(io_mod.getIo());
    var meta = try session_user_meta.Index.load(alloc, dir);
    defer meta.deinit();
    return load_conversation_archive_from_file(alloc, file, try file.length(io_mod.getIo()), true, &meta);
}

/// Replays an owned immutable admission projection through the normal context
/// reducer, including checkpoint coverage, without any temporary disk writer.
pub fn loadBackgroundProjectionHistory(alloc: Allocator, dir: *io_mod.VerifiedDir, bytes: []const u8) ![]session.HistoryTurn {
    var meta = try session_user_meta.Index.load(alloc, dir);
    defer meta.deinit();
    var source = HistoryFrameSource{ .log_file = undefined, .log_length = bytes.len, .immutable_log = true, .memory_bytes = bytes, .meta = &meta };
    defer source.deinit(alloc);
    var seq: u64 = 0;
    var work_id: ?[]u8 = null;
    defer if (work_id) |value| alloc.free(value);
    const history = try replayConversationHistory(alloc, &source, &seq, &work_id, null);
    errdefer session.freeHistoryTurnSlice(alloc, history);
    try restoreContextResultBodies(alloc, dir, history);
    return history;
}

fn clearRecoveryAsked(dir: *io_mod.VerifiedDir) void {
    dir.dir.deleteFile(io_mod.getIo(), recovery_asked_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => telemetry.log(.err, "session", .{}, "recovery ask marker clear failed err={s}", .{@errorName(err)}),
    };
}

/// Records that resume suppressed this checkpoint's auto-continue once.
/// Advisory like owner.live: write failures degrade to a single suppression
/// instead of blocking the resume.
pub fn markRecoveryAsked(alloc: Allocator, dir: *io_mod.VerifiedDir) void {
    const body = std.fmt.allocPrint(alloc, "{{\"asked_at_ms\":{d}}}\n", .{io_mod.milliTimestamp()}) catch |err| {
        telemetry.log(.err, "session", .{}, "recovery ask marker allocation failed err={s}", .{@errorName(err)});
        return;
    };
    defer mem_utils.free(alloc, body);
    io_mod.durableReplaceVerified(alloc, dir, recovery_asked_file, body) catch |err| {
        telemetry.log(.err, "session", .{}, "recovery ask marker write failed err={s}", .{@errorName(err)});
    };
}

/// True when a prior resume already suppressed this checkpoint. Read at
/// decision time; the marker is written mid-session, after the open.
pub fn recoveryWasAsked(dir: *io_mod.VerifiedDir) bool {
    return entryExists(dir, recovery_asked_file) catch |err| blk: {
        telemetry.log(.err, "session", .{}, "recovery ask marker probe failed err={s}", .{@errorName(err)});
        break :blk false;
    };
}

/// Inline tool-result output budget for the durable recovery checkpoint.
/// Larger outputs live in the session's result store and the checkpoint
/// carries their content-addressed handle instead.
const recovery_checkpoint_inline_output_max_bytes: usize = result_store.preview_bytes;

/// Inline budget for committed-edit previous/after snapshots inside durable
/// records (conversation log, recovery checkpoint). Larger contents move to a
/// result-store artifact and the record carries its content-addressed handle.
const file_presentation_inline_max_bytes: usize = result_store.preview_bytes;

fn presentationNeedsSpill(presentation: types.CommittedFilePresentation) !bool {
    if (!types.committedFilePresentationContentSourceValid(presentation)) {
        return error.InvalidCommittedFilePresentation;
    }
    if (presentation.content_handle != null) return false;
    const previous_bytes = if (presentation.previous_content) |content| content.len else 0;
    const after_bytes = if (presentation.after_content) |content| content.len else 0;
    return previous_bytes +| after_bytes > file_presentation_inline_max_bytes;
}

fn ensureWritableChildCapability(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    capability: *?session_child_store.SessionChildCapability,
    replace_ops: io_mod.DurableOps,
) !*session_child_store.SessionChildCapability {
    if (capability.* == null) {
        const base = try io_mod.dirRealpathAlloc(alloc, dir.dir, ".");
        defer mem_utils.free(alloc, base);
        capability.* = if (builtin.is_test)
            try session_child_store.SessionChildCapability.initForTesting(
                alloc,
                dir.dir,
                base,
                .writable,
                .{ .replace_ops = replace_ops },
            )
        else
            try session_child_store.SessionChildCapability.init(
                alloc,
                dir.dir,
                base,
                .writable,
            );
    }
    return &capability.*.?;
}

/// Spills one result's oversized diff snapshots into the session result
/// store, returning a copy whose presentation carries only the handle. Store
/// or path failures keep the presentation inline so a hiccup cannot block the
/// enclosing commit. `capability` is opened lazily and reused across calls.
fn spillResultFilePresentation(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    capability: *?session_child_store.SessionChildCapability,
    replace_ops: io_mod.DurableOps,
    result: types.PersistedToolResult,
) !types.PersistedToolResult {
    const presentation = result.committed_file_presentation orelse return result;
    if (!try presentationNeedsSpill(presentation)) return result;
    const managed = ensureWritableChildCapability(alloc, dir, capability, replace_ops) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.event(.warn, "session", "diff_content_spill_unavailable", .{}, "err={s}; keeping presentation inline", .{@errorName(err)});
            return result;
        },
    };
    const handle = result_store.storeDiffContentManaged(
        alloc,
        managed,
        result.tool_call_id,
        presentation.previous_content,
        presentation.after_content,
        result_store.diff_content_max_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.event(.err, "session", "diff_content_spill_failed", .{}, "call_id={s} err={s}; keeping presentation inline", .{ result.tool_call_id, @errorName(err) });
            return result;
        },
    };
    telemetry.event(.info, "session", "diff_content_spilled", .{}, "call_id={s} previous_bytes={d} after_bytes={d}", .{
        result.tool_call_id,
        if (presentation.previous_content) |content| content.len else 0,
        if (presentation.after_content) |content| content.len else 0,
    });
    var projected = result;
    var projected_presentation = presentation;
    projected_presentation.previous_content = null;
    projected_presentation.after_content = null;
    projected_presentation.content_handle = handle;
    projected.committed_file_presentation = projected_presentation;
    return projected;
}

/// Returns a copy of `turn` whose oversized committed-edit snapshots are
/// spilled to the session result store. Untouched payloads keep borrowing the
/// source turn; spilled handles and projected slices are allocated from
/// `alloc`, which the caller releases in bulk after the append. Only OOM
/// propagates; store failures keep the offending presentation inline.
fn spillHistoryTurnFilePresentations(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    turn: types.HistoryTurn,
) !types.HistoryTurn {
    const execution = switch (turn) {
        .assistant => |entry| entry.execution,
        .interrupted => |entry| entry.execution,
        .compacted_summary => return turn,
    };
    var needs_spill = false;
    scan: for (execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            if (result.committed_file_presentation) |presentation| {
                if (try presentationNeedsSpill(presentation)) {
                    needs_spill = true;
                    break :scan;
                }
            }
        }
    }
    if (!needs_spill) return turn;

    var capability: ?session_child_store.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    const steps = try alloc.alloc(types.ToolExecutionStep, execution.tool_steps.len);
    for (execution.tool_steps, 0..) |step, index| {
        steps[index] = step;
        var step_needs_spill = false;
        for (step.tool_results) |result| {
            if (result.committed_file_presentation) |presentation| {
                if (try presentationNeedsSpill(presentation)) {
                    step_needs_spill = true;
                    break;
                }
            }
        }
        if (!step_needs_spill) continue;
        const results = try alloc.alloc(types.PersistedToolResult, step.tool_results.len);
        for (step.tool_results, 0..) |result, result_index| {
            results[result_index] = try spillResultFilePresentation(alloc, dir, &capability, .{}, result);
        }
        steps[index].tool_results = results;
    }
    var projected = turn;
    switch (projected) {
        .assistant => |*entry| entry.execution.tool_steps = steps,
        .interrupted => |*entry| entry.execution.tool_steps = steps,
        .compacted_summary => {},
    }
    return projected;
}

/// Appends one durable history turn after projecting oversized committed-file
/// snapshots into the session result store. Every product path that seeds,
/// imports, restores, or commits history uses this boundary.
fn appendPersistedHistoryTurn(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    writer: *ConversationWriter,
    timestamp_ms: i64,
    turn: types.HistoryTurn,
) !void {
    if (turn == .compacted_summary) {
        const frames = try persistCheckpointFrames(alloc, dir, turn.compacted_summary.frames);
        defer types.freeImageAttachmentSlice(alloc, frames);
        var persisted = turn.compacted_summary;
        persisted.frames = frames;
        return writer.appendHistoryTurn(alloc, timestamp_ms, .{ .compacted_summary = persisted });
    }
    var spill_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(spill_arena);
    const projected = try spillHistoryTurnFilePresentations(
        spill_arena.allocator(),
        dir,
        turn,
    );
    try writer.appendHistoryTurn(alloc, timestamp_ms, projected);
}

/// Returns a copy of the checkpoint whose oversized tool-result outputs are
/// spilled to the session result store and replaced by their handle. The
/// source checkpoint is borrowed; the projection owns only its own
/// allocations, and `alloc` is expected to free them in bulk. Spill failures
/// keep the offending result inline so a store hiccup cannot block the
/// checkpoint write.
fn spillRecoveryCheckpointOutputs(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    checkpoint: session_codec.RecoveryCheckpoint,
) !session_codec.RecoveryCheckpoint {
    return spillRecoveryCheckpointOutputsWithOps(alloc, dir, checkpoint, .{});
}

fn spillRecoveryCheckpointOutputsWithOps(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    checkpoint: session_codec.RecoveryCheckpoint,
    replace_ops: io_mod.DurableOps,
) !session_codec.RecoveryCheckpoint {
    var spills = false;
    scan: for (checkpoint.execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            if (result.output_handle != null or
                result.output.len > recovery_checkpoint_inline_output_max_bytes)
            {
                spills = true;
                break :scan;
            }
            if (result.committed_file_presentation) |presentation| {
                if (try presentationNeedsSpill(presentation)) {
                    spills = true;
                    break :scan;
                }
            }
        }
    }
    if (!spills) return checkpoint;

    var capability: ?session_child_store.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    const steps = try alloc.alloc(types.ToolExecutionStep, checkpoint.execution.tool_steps.len);
    for (checkpoint.execution.tool_steps, 0..) |step, index| {
        steps[index] = step;
        var results_changed = false;
        for (step.tool_results) |result| {
            if (result.output_handle != null or
                result.output.len > recovery_checkpoint_inline_output_max_bytes)
            {
                results_changed = true;
                break;
            }
            if (result.committed_file_presentation) |presentation| {
                if (try presentationNeedsSpill(presentation)) {
                    results_changed = true;
                    break;
                }
            }
        }
        if (!results_changed) continue;
        const results = try alloc.alloc(types.PersistedToolResult, step.tool_results.len);
        for (step.tool_results, 0..) |result, result_index| {
            results[result_index] = try projectRecoveryResult(alloc, dir, &capability, replace_ops, result);
        }
        steps[index].tool_results = results;
    }
    var projected = checkpoint;
    projected.execution.tool_steps = steps;
    return projected;
}

fn projectRecoveryResult(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    capability: *?session_child_store.SessionChildCapability,
    replace_ops: io_mod.DurableOps,
    result: types.PersistedToolResult,
) !types.PersistedToolResult {
    var projected = result;
    // Only spill output the restore path can read back; larger inline output
    // stays put and the oversize guard in writeConversationRecoveryState
    // covers the checkpoint as a whole.
    if (projected.output_handle == null and
        projected.output.len > recovery_checkpoint_inline_output_max_bytes and
        projected.output.len <= result_store.stored_text_max_bytes)
    {
        const managed = ensureWritableChildCapability(alloc, dir, capability, replace_ops) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                telemetry.event(.warn, "session", "recovery_checkpoint_spill_unavailable", .{}, "err={s}; keeping result inline", .{@errorName(err)});
                return projected;
            },
        };
        const handle = result_store.storeLargeResultManaged(
            alloc,
            managed,
            result.tool_call_id,
            result.tool_name,
            result.output,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                telemetry.event(.err, "session", "recovery_checkpoint_spill_failed", .{}, "tool_call_id={s} err={s}; keeping result inline", .{ result.tool_call_id, @errorName(err) });
                return projected;
            },
        };
        projected.output_handle = handle;
        projected.stored_output_bytes = result.output.len;
    }
    if (projected.output_handle != null and projected.output.len != 0) {
        if (projected.preview == null) {
            projected.preview = try result_store.previewText(alloc, result.output, result_store.preview_bytes);
        }
        projected.output = "";
    }
    return spillResultFilePresentation(alloc, dir, capability, replace_ops, projected);
}

fn loadConversationPermissionState(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
) !session_permission_state.State {
    const bytes = readManagedFileAlloc(
        alloc,
        dir,
        permission_state_file,
        session_codec.max_permission_state_bytes,
    ) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer mem_utils.free(alloc, bytes);
    return session_codec.decodePermissionState(alloc, bytes);
}

/// Reads a sequence-bound recovery sidecar without replaying history or loading
/// result bodies. The caller owns the checkpoint and must supply the selected
/// conversation's last sequence. Missing and stale checkpoints return null.
pub fn loadConversationRecoveryCheckpoint(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    conversation_seq: u64,
) !?session_codec.RecoveryCheckpoint {
    const bytes = readManagedFileAlloc(
        alloc,
        dir,
        recovery_checkpoint_file,
        session_codec.max_recovery_checkpoint_bytes + 128,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer mem_utils.free(alloc, bytes);
    var parsed = std.json.parseFromSlice(struct {
        conversation_seq: u64,
        checkpoint: std.json.Value,
    }, alloc, bytes, .{
        .max_value_len = session_codec.max_recovery_checkpoint_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRecoveryCheckpoint,
    };
    defer parsed.deinit();
    if (parsed.value.conversation_seq < conversation_seq) return null;
    if (parsed.value.conversation_seq != conversation_seq) return error.InvalidRecoveryCheckpoint;
    var checkpoint = session_codec.parseRecoveryCheckpoint(alloc, parsed.value.checkpoint) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRecoveryCheckpoint,
    };
    errdefer checkpoint.deinit(alloc);
    // Inline fields written by earlier branch builds stay authoritative.
    if (!splitRecoveryMetadata(checkpoint).meta.isEmpty()) return checkpoint;
    var meta = (try session_user_meta.loadRecovery(alloc, dir, conversation_seq, checkpoint.turn_id, checkpoint.user.text)) orelse return checkpoint;
    defer meta.deinit();
    checkpoint.user.skills = try session_user_meta.dupeNames(alloc, meta.value.skills);
    if (meta.value.presentation_id) |id| checkpoint.user.presentation_id = try mem_utils.dupe(alloc, id);
    checkpoint.user.root_turn_id = meta.value.root_turn_id;
    checkpoint.skill_ambiguities = try session_user_meta.dupeNames(alloc, meta.value.skill_ambiguities);
    checkpoint.skill_selection_captured = meta.value.skill_selection_captured;
    return checkpoint;
}

fn loadConversationStateIfPresent(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    expected_session_id: []const u8,
) !?session_codec.DurableSessionState {
    return load_conversation_state_at_boundary(alloc, dir, expected_session_id, null, null, null, null);
}

/// Loads owned detail state, distinguishing unreadable conversation history
/// from supporting-file errors. Writable resume retains its original errors.
pub fn loadConversationDetailState(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    session_id: []const u8,
) !session_codec.DurableSessionState {
    var history_failed = false;
    return (load_conversation_state_at_boundary(alloc, dir, session_id, null, null, &history_failed, null) catch |err| {
        if (err == error.OutOfMemory or err == error.AccessDenied or !history_failed) return err;
        telemetry.log(.warn, "session", .{}, "conversation detail history unavailable id={s} err={s}", .{ session_id, @errorName(err) });
        return error.ConversationHistoryUnavailable;
    }) orelse error.UnsupportedSessionSchema;
}

fn load_conversation_state_at_boundary(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    expected_session_id: []const u8,
    recovery: ?ConversationRecoveryBoundary,
    replay_window: ?ConversationReplayWindow,
    history_failed: ?*bool,
    history_source: ?*HistoryFrameSource,
) !?session_codec.DurableSessionState {
    const metadata_bytes = readManagedFileAlloc(
        alloc,
        dir,
        manifest_file,
        session_codec.max_session_metadata_bytes,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer mem_utils.free(alloc, metadata_bytes);
    if (!try isConversationMetadata(alloc, metadata_bytes)) return null;

    var metadata = try session_codec.decodeSessionMetadata(alloc, metadata_bytes);
    defer metadata.deinit();
    if (!std.mem.eql(u8, metadata.value.id, expected_session_id)) {
        return error.InvalidSessionMetadata;
    }
    // External detail must still hide child sessions even when their log
    // cannot be read. The metadata bit covers children without an owner file.
    if (history_failed != null and metadata.value.subagent_child) return error.SessionNotFound;
    var conversation_seq: u64 = 0;
    var open_work_id: ?[]u8 = null;
    defer if (open_work_id) |work_id| mem_utils.free(alloc, work_id);
    const history = blk: {
        errdefer if (history_failed) |failed| {
            failed.* = true;
        };
        var event_file = try openManagedFile(dir, events_file, .read_only);
        defer event_file.close(io_mod.getIo());
        const length = if (recovery) |boundary| boundary.bytes else try event_file.length(io_mod.getIo());
        var meta = try session_user_meta.Index.load(alloc, dir);
        defer meta.deinit();
        // Recovery boundaries keep the raw-log path; the snapshot cache covers
        // only full loads, where a prefix replay splices into the live log.
        if (recovery != null) {
            var pure_log = HistoryFrameSource{ .log_file = event_file, .log_length = length, .limit = length, .meta = &meta };
            break :blk try replayConversationHistory(alloc, &pure_log, &conversation_seq, &open_work_id, replay_window);
        }
        var owned_source: HistoryFrameSource = undefined;
        const frames = history_source orelse frames_blk: {
            owned_source = try HistoryFrameSource.open(alloc, dir, expected_session_id, event_file, length);
            break :frames_blk &owned_source;
        };
        defer if (history_source == null) frames.deinit(alloc);
        frames.meta = &meta;
        const result = replayConversationHistory(alloc, frames, &conversation_seq, &open_work_id, replay_window) catch |err| retry: {
            if (err == error.OutOfMemory or frames.verified == null) return err;
            // A cache-sourced replay failure is a cache problem, not a log
            // problem: retry once from the raw log so the cache can never fail
            // a load. The writable caller owns rebuild decisions; read-only
            // loads just fall back.
            telemetry.log(.warn, "session", .{}, "history cache replay rejected id={s} err={s}; reading log", .{ expected_session_id, @errorName(err) });
            conversation_seq = 0;
            open_work_id = null;
            frames.verified_cleanup(alloc);
            frames.reset();
            if (history_source != null) history_snapshot.deleteForRebuild(dir);
            break :retry try replayConversationHistory(alloc, frames, &conversation_seq, &open_work_id, replay_window);
        };
        break :blk result;
    };
    errdefer session.freeHistoryTurnSlice(alloc, history);
    if (recovery == null) try restoreContextResultBodies(alloc, dir, history);
    const latest_work_id = if (recovery != null and recovery.?.turn_open and open_work_id != null)
        open_work_id
    else
        latestConversationWorkId(history);
    const last_work_id = if (latest_work_id) |work_id|
        try mem_utils.dupe(alloc, work_id)
    else
        null;
    errdefer if (last_work_id) |work_id| mem_utils.free(alloc, work_id);
    var usage: ?session_usage.Snapshot = try session_usage_sidecar.loadConversation(
        alloc,
        dir,
        expected_session_id,
        metadata.value.updated_at_ms,
    );
    errdefer if (usage) |*snapshot| snapshot.deinit(alloc);
    var permission_state = try loadConversationPermissionState(alloc, dir);
    errdefer permission_state.deinit(alloc);
    var recovery_checkpoint = if (recovery == null)
        try loadConversationRecoveryCheckpoint(alloc, dir, conversation_seq)
    else
        null;
    errdefer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    if (recovery_checkpoint) |*checkpoint| {
        var capability: ?session_child_store.SessionChildCapability = null;
        defer if (capability) |*value| value.deinit();
        try restoreExecutionResultBodies(alloc, dir, &capability, &checkpoint.execution);
        if (checkpoint.user.work_id == null) {
            checkpoint.user.work_id = open_work_id;
            open_work_id = null;
        }
    }
    const id = try mem_utils.dupe(alloc, metadata.value.id);
    errdefer mem_utils.free(alloc, id);
    const origin = try mem_utils.dupe(alloc, metadata.value.origin_workspace_root);
    errdefer mem_utils.free(alloc, origin);
    const workspace = try mem_utils.dupe(alloc, metadata.value.workspace_root);
    errdefer mem_utils.free(alloc, workspace);
    const model = try mem_utils.dupe(alloc, metadata.value.model);
    errdefer mem_utils.free(alloc, model);
    const language = session.ConversationLanguage.fromSlice(
        metadata.value.conversation_language,
    ) catch return error.InvalidSessionMetadata;
    const provider = metadata.value.provider;
    const effort = types.ReasoningEffort.parse(metadata.value.effort) orelse
        return error.InvalidSessionMetadata;
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = metadata.value.created_at_ms,
        .updated_at_ms = metadata.value.updated_at_ms,
        .conversation_language = language,
        .preferences = .{
            .provider = provider,
            .model = model,
            .effort = effort,
            .fast_mode = metadata.value.fast_mode,
        },
        .history = history,
        .context_history_start = latestConversationCheckpointIndex(history),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .permission_state = permission_state,
        .last_subagent_work_id = last_work_id,
        .usage = usage,
        .recovery_checkpoint = recovery_checkpoint,
        .subagent_child = metadata.value.subagent_child,
    };
}

fn latestConversationWorkId(history: []const session.HistoryTurn) ?[]const u8 {
    var latest: ?[]const u8 = null;
    for (history) |turn| {
        if (session.historyTurnWorkId(turn)) |work_id| latest = work_id;
    }
    return latest;
}

pub fn hasConversationMetadata(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
) !bool {
    const bytes = (try readConversationMetadataBytes(alloc, dir)) orelse return false;
    defer mem_utils.free(alloc, bytes);
    return isConversationMetadata(alloc, bytes);
}

pub const ConversationRecoveryBoundary = struct {
    bytes: u64 = 0,
    seq: u64 = 0,
    timestamp_ms: i64 = 0,
    turn_open: bool = false,
};

fn find_conversation_recovery_boundary(alloc: Allocator, dir: *io_mod.VerifiedDir) !ConversationRecoveryBoundary {
    const scan = try scan_conversation_recovery(alloc, dir);
    if (scan.complete) return error.SessionRecoveryNotNeeded;
    return scan.boundary;
}

const ConversationRecovery = struct {
    boundary: ConversationRecoveryBoundary,
    usage_incomplete: bool,
};

pub fn classify_conversation_recovery(alloc: Allocator, dir: *io_mod.VerifiedDir, session_id: []const u8) !ConversationRecovery {
    const scan = try scan_conversation_recovery(alloc, dir);
    const usage_incomplete = try session_usage_sidecar.has_recoverable_corruption(alloc, dir, session_id);
    if (scan.complete and !usage_incomplete) return error.SessionRecoveryNotNeeded;
    return .{ .boundary = scan.boundary, .usage_incomplete = usage_incomplete };
}

/// Reads only. The existing transition validator remains the record authority.
fn scan_conversation_recovery(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
) !struct { boundary: ConversationRecoveryBoundary, complete: bool } {
    var history_buffer: [8192]u8 = undefined;
    var reader = try ConversationHistoryReader.init(alloc, dir, &history_buffer);
    defer reader.deinit();
    const file = reader.file;
    const length = reader.length;
    reader.length = 0;
    var state = ConversationWriter{ .alloc = alloc, .file = file };
    defer {
        state.clearPendingToolCalls();
        state.pending_tool_calls.deinit(alloc);
        state.pending_tool_call_index.deinit(alloc);
    }
    var boundary: ConversationRecoveryBoundary = .{};
    var offset: u64 = 0;
    var coverage_seq: u64 = 0;
    var coverage_progress: ConversationProgress = .{};
    var buffer: [8192]u8 = undefined;
    var lines = file.reader(io_mod.getIo(), &buffer);
    var coverage_buffer: [8192]u8 = undefined;
    var coverage_lines = file.reader(io_mod.getIo(), &coverage_buffer);
    scan: while (offset < length) {
        const line = session_replay.readBufferedLine(alloc, &lines, length, null) catch |err| switch (err) {
            error.TruncatedEventFrame, error.EventFrameTooLarge => break,
            else => return err,
        } orelse break;
        defer mem_utils.free(alloc, line.bytes);
        var decoded = session_event.decodeConversationFrame(alloc, line.bytes) catch |err| switch (err) {
            error.InvalidConversationFrame => break,
            else => return err,
        };
        defer decoded.deinit();
        session_event.validateConversationTransition(.{
            .last_seq = state.last_seq,
            .latest_checkpoint_coverage = state.latest_checkpoint_coverage,
            .pending_tool_calls = state.pending_tool_calls.items,
            .pending_tool_call_index = &state.pending_tool_call_index,
        }, decoded.value) catch break;
        if (decoded.value.event == .context_checkpoint) {
            const coverage = decoded.value.event.context_checkpoint.covers_through_seq;
            // Coverage is monotone, so historical cuts need only one extra scan.
            while (coverage_seq < coverage) {
                const covered = (try session_replay.readBufferedLine(alloc, &coverage_lines, offset, null)) orelse
                    return error.SessionRecoveryBoundaryInvalid;
                defer mem_utils.free(alloc, covered.bytes);
                var frame = try session_event.decodeConversationFrame(alloc, covered.bytes);
                defer frame.deinit();
                try coverage_progress.observe(frame.value.seq, frame.value.event, null);
                coverage_seq = frame.value.seq;
            }
            if (coverage_progress.pending != 0) break :scan;
        }
        state.applyReplayedEvent(decoded.value.seq, decoded.value.event) catch |err| switch (err) {
            error.InvalidConversationFrame => break :scan,
            else => return err,
        };
        // A valid frame must also be replayable before it can extend the copy.
        reader.length = line.next_offset;
        if (reader.next() catch |err| switch (err) {
            error.InvalidConversationFrame, error.ConversationSizeOverflow => break :scan,
            else => return err,
        }) |turn| session.freeHistoryTurn(alloc, turn);
        offset = line.next_offset;
        if (!state.turn_open or
            (decoded.value.event == .context_checkpoint and state.pending_tool_calls.items.len == 0))
        {
            boundary = .{
                .bytes = offset,
                .seq = state.last_seq,
                .timestamp_ms = decoded.value.timestamp_ms,
                .turn_open = state.turn_open,
            };
        }
    }
    const complete = offset == length and boundary.bytes == length;
    if (!complete and boundary.bytes == 0) return error.SessionRecoveryBoundaryInvalid;
    telemetry.event(.warn, "session", "conversation_recovery_boundary", .{}, "source_bytes={d} retained_bytes={d} through_seq={d}", .{ length, boundary.bytes, boundary.seq });
    return .{ .boundary = boundary, .complete = complete };
}

/// Caller owns the returned complete archive, with a checkpointed open turn
/// explicitly interrupted rather than scheduling its abandoned continuation.
pub fn load_conversation_recovery_state(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    boundary: ConversationRecoveryBoundary,
) !session_codec.DurableSessionState {
    const loaded = load_conversation_state_at_boundary(alloc, dir, session_id, boundary, null, null, null) catch |err| switch (err) {
        error.InvalidSessionMetadata, error.InvalidSessionFormat => return error.SessionRecoveryBoundaryInvalid,
        else => return err,
    };
    var state = loaded orelse return error.SessionRecoveryBoundaryInvalid;
    errdefer state.deinit(alloc);
    const file = try openManagedFile(dir, events_file, .read_only);
    defer file.close(io_mod.getIo());
    var meta = try session_user_meta.Index.load(alloc, dir);
    defer meta.deinit();
    const archive = try load_conversation_archive_from_file(alloc, file, boundary.bytes, boundary.turn_open, &meta);
    session.freeHistoryTurnSlice(alloc, state.history);
    state.history = archive;
    state.context_history_start = latestConversationCheckpointIndex(archive);
    return state;
}

/// Installs exact validated records in an unpublished target; never edits source.
pub fn copy_conversation_recovery_prefix(
    alloc: Allocator,
    source: *io_mod.VerifiedDir,
    target: *io_mod.VerifiedDir,
    boundary: ConversationRecoveryBoundary,
) !void {
    const input = try openManagedFile(source, events_file, .read_only);
    defer input.close(io_mod.getIo());
    const output = try openManagedFile(target, events_file, .read_write);
    defer output.close(io_mod.getIo());
    var buffer: [8192]u8 = undefined;
    var offset: u64 = 0;
    while (offset < boundary.bytes) {
        const count: usize = @intCast(@min(buffer.len, boundary.bytes - offset));
        if (try input.readPositionalAll(io_mod.getIo(), buffer[0..count], offset) != count)
            return error.SessionRecoveryBoundaryInvalid;
        try output.writePositionalAll(io_mod.getIo(), buffer[0..count], offset);
        offset += count;
    }
    if (boundary.turn_open) {
        const interrupted = try session_event.encodeConversationFrame(alloc, .{
            .seq = try std.math.add(u64, boundary.seq, 1),
            .timestamp_ms = boundary.timestamp_ms,
            .event = .{ .interrupted = .{ .reason = .failed } },
        });
        defer mem_utils.free(alloc, interrupted);
        try output.writePositionalAll(io_mod.getIo(), interrupted, offset);
        offset = try std.math.add(u64, offset, interrupted.len);
    }
    try output.setLength(io_mod.getIo(), offset);
    try io_mod.syncFile(output);
    telemetry.event(.info, "session", "conversation_recovery_prefix", .{}, "bytes={d} through_seq={d} interrupted={}", .{ boundary.bytes, boundary.seq, boundary.turn_open });
}

test "conversation recovery boundary validates prefix and never edits source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const prefix =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"fact\"}") ++
        session_event.testFrame(2, 1, "\"assistant\":{\"text\":\"saved\"}") ++
        session_event.testFrame(3, 1, "\"turn_completed\":{}");
    const suffixes = [_][]const u8{
        "{",
        "invalid\n",
        session_event.testFrame(99, 1, "\"user\":{\"text\":\"wrong sequence\"}"),
        session_event.testFrame(4, 1, "\"context_checkpoint\":{\"covers_through_seq\":9,\"summary\":\"invalid coverage\"}"),
        session_event.testFrame(4, 1, "\"user\":{\"text\":\"unfinished batch\"}") ++
            session_event.testFrame(5, 1, "\"tool_call\":{\"call_id\":\"one\",\"tool_name\":\"shell\",\"arguments_json\":\"{}\"}") ++
            session_event.testFrame(6, 1, "\"tool_call\":{\"call_id\":\"two\",\"tool_name\":\"shell\",\"arguments_json\":\"{}\"}") ++
            session_event.testFrame(7, 1, "\"interrupted\":{\"reason\":\"failed\"}") ++ "invalid\n",
    };
    for (suffixes) |suffix| {
        const bytes = try std.mem.concat(alloc, u8, &.{ prefix, suffix });
        defer alloc.free(bytes);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .data = bytes, .flags = .{ .permissions = private_file_permissions } });
        const boundary = try find_conversation_recovery_boundary(alloc, &dir);
        try std.testing.expectEqual(prefix.len, boundary.bytes);
        try std.testing.expectEqual(@as(u64, 3), boundary.seq);
        try std.testing.expect(!boundary.turn_open);
        const actual = try readManagedFileAlloc(alloc, &dir, events_file, bytes.len);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(bytes, actual);
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .data = prefix, .flags = .{ .permissions = private_file_permissions } });
    try std.testing.expectError(error.SessionRecoveryNotNeeded, find_conversation_recovery_boundary(alloc, &dir));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .data = "invalid\n", .flags = .{ .permissions = private_file_permissions } });
    try std.testing.expectError(error.SessionRecoveryBoundaryInvalid, find_conversation_recovery_boundary(alloc, &dir));
}

test "conversation recovery rejects checkpoint cuts inside tool batches" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const prefix =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"request\"}") ++
        session_event.testFrame(2, 1, "\"tool_call\":{\"call_id\":\"one\",\"tool_name\":\"shell\",\"arguments_json\":\"{}\"}") ++
        session_event.testFrame(3, 1, "\"tool_call\":{\"call_id\":\"two\",\"tool_name\":\"shell\",\"arguments_json\":\"{}\"}") ++
        session_event.testFrame(4, 1, "\"tool_result\":{\"call_id\":\"one\",\"tool_name\":\"shell\",\"status\":\"success\",\"artifact_ref\":\"one.txt\",\"stored_bytes\":0,\"completeness\":\"complete\"}") ++
        session_event.testFrame(5, 1, "\"tool_result\":{\"call_id\":\"two\",\"tool_name\":\"shell\",\"status\":\"success\",\"artifact_ref\":\"two.txt\",\"stored_bytes\":0,\"completeness\":\"complete\"}") ++
        session_event.testFrame(6, 1, "\"turn_completed\":{}");
    for ([_]u64{ 1, 2, 3, 4, 5, 6 }) |coverage| {
        for ([_][]const u8{ "", "invalid\n" }) |tail| {
            const bytes = try std.fmt.allocPrint(alloc, "{s}{{\"schema_version\":{d},\"seq\":7,\"timestamp_ms\":1,\"event\":{{\"context_checkpoint\":{{\"covers_through_seq\":{d},\"summary\":\"checkpoint\"}}}}}}\n{s}", .{ prefix, session_event.conversation_schema_version, coverage, tail });
            defer alloc.free(bytes);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .data = bytes, .flags = .{ .permissions = private_file_permissions } });
            if (coverage >= 2 and coverage <= 4) {
                const boundary = try find_conversation_recovery_boundary(alloc, &dir);
                try std.testing.expectEqual(prefix.len, boundary.bytes);
                try std.testing.expectEqual(@as(u64, 6), boundary.seq);
            } else if (tail.len == 0) {
                try std.testing.expectError(error.SessionRecoveryNotNeeded, find_conversation_recovery_boundary(alloc, &dir));
            } else {
                const boundary = try find_conversation_recovery_boundary(alloc, &dir);
                try std.testing.expectEqual(bytes.len - tail.len, boundary.bytes);
            }
        }
    }
}

test "conversation recovery allocation failures do not become corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .flags = .{ .permissions = private_file_permissions }, .data = session_event.testFrame(1, 1, "\"user\":{\"text\":\"fact\"}") ++
        session_event.testFrame(2, 1, "\"assistant\":{\"text\":\"saved\"}") ++
        session_event.testFrame(3, 1, "\"turn_completed\":{}") ++
        session_event.testFrame(4, 1, "\"context_checkpoint\":{\"covers_through_seq\":1,\"summary\":\"retained fact\"}") ++
        session_event.testFrame(5, 1, "\"user\":{\"text\":\"pending\"}") ++
        session_event.testFrame(6, 1, "\"tool_call\":{\"call_id\":\"call1\",\"tool_name\":\"shell\",\"arguments_json\":\"{}\"}") ++ "invalid\n" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: Allocator, source: *io_mod.VerifiedDir) !void {
            const boundary = try find_conversation_recovery_boundary(alloc, source);
            try std.testing.expectEqual(@as(u64, 4), boundary.seq);
        }
    }.check, .{&dir});
}

test "conversation recovery state preserves allocation errors and contains invalid metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = manifest_file, .flags = .{ .permissions = private_file_permissions }, .data = "{\"schema_version\":4,\"id\":\"recovery-source\",\"created_at_ms\":1,\"updated_at_ms\":1,\"origin_workspace_root\":\"/tmp\",\"workspace_root\":\"/tmp\",\"conversation_language\":\"en\",\"provider\":{\"name\":\"local\",\"binding\":\"5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a\"},\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false,\"title\":null,\"subagent_child\":false}" });
    const prefix =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"fact\"}") ++
        session_event.testFrame(2, 1, "\"assistant\":{\"text\":\"saved\"}") ++
        session_event.testFrame(3, 1, "\"turn_completed\":{}");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = events_file, .flags = .{ .permissions = private_file_permissions }, .data = prefix ++ "invalid\n" });
    const boundary = try find_conversation_recovery_boundary(alloc, &dir);
    try std.testing.expectError(error.SessionRecoveryBoundaryInvalid, load_conversation_recovery_state(alloc, &dir, "wrong-id", boundary));
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, source: *io_mod.VerifiedDir, cut: ConversationRecoveryBoundary) !void {
            var state = try load_conversation_recovery_state(a, source, "recovery-source", cut);
            defer state.deinit(a);
            try std.testing.expectEqual(@as(usize, 1), state.history.len);
            try std.testing.expect(state.recovery_checkpoint == null);
        }
    }.check, .{ &dir, boundary });
}

/// Reads and validates current metadata once. The caller owns the decoded value.
pub fn readConversationMetadata(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
) !?session_codec.DecodedSessionMetadata {
    const bytes = (try readConversationMetadataBytes(alloc, dir)) orelse return null;
    defer mem_utils.free(alloc, bytes);
    if (!try isConversationMetadata(alloc, bytes)) return null;
    return session_codec.decodeSessionMetadata(alloc, bytes) catch |err| switch (err) {
        error.SessionMetadataTooLarge => error.InvalidSessionFormat,
        else => err,
    };
}

fn readConversationMetadataBytes(alloc: Allocator, dir: *io_mod.VerifiedDir) !?[]u8 {
    const bytes = readManagedFileAlloc(
        alloc,
        dir,
        manifest_file,
        session_codec.max_session_metadata_bytes,
    ) catch |err| switch (err) {
        error.FileNotFound, error.InvalidSessionFormat => return null,
        else => return err,
    };
    return bytes;
}

/// True for current-schema metadata, false for another schema version.
/// Bytes that are not a JSON object with a schema version are corrupt.
fn isConversationMetadata(alloc: Allocator, bytes: []const u8) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSessionFormat,
    };
    defer parsed.deinit();
    const object = if (parsed.value == .object) parsed.value.object else return error.InvalidSessionFormat;
    const version = object.get("schema_version") orelse return error.InvalidSessionFormat;
    return version == .number_string and std.mem.eql(u8, version.number_string, "4");
}

fn openConversationWritableSession(
    alloc: Allocator,
    writable: *WritableSessionDir,
) !LoadedWritableSession {
    var event_file = try openManagedFile(&writable.dir, events_file, .read_write);
    const log_length = try event_file.length(io_mod.getIo());

    // Verify the replay cache against the log, then scan from it. Any
    // cache-origin failure discards the cache and retries from the raw log, so
    // a bad cache can never block a resume.
    var source: ?HistoryFrameSource = null;
    var replay_scan: ConversationReplayScan = .{};
    var conversation_writer: ConversationWriter = undefined;
    var snapshot_writer: ?history_snapshot.Writer = null;
    var cache_retry_spent = false;
    while (true) {
        source = try HistoryFrameSource.open(alloc, &writable.dir, writable.session_id, event_file, log_length);
        const used_cache = !cache_retry_spent and source.?.verified != null;
        snapshot_writer = if (source.?.immutable_log)
            null
        else if (source.?.verified) |*verified|
            history_snapshot.Writer.beginAppend(alloc, &writable.dir, verified.prefix_file_bytes) catch |err| blk: {
                telemetry.log(.warn, "session", .{}, "history cache append-open failed id={s} err={s}", .{ writable.session_id, @errorName(err) });
                break :blk null;
            }
        else if (log_length == 0)
            // A brand-new conversation keeps the minimal durable footprint; the
            // cache is built by the first resume with real content.
            null
        else
            history_snapshot.Writer.beginReplace(alloc, &writable.dir, writable.session_id) catch |err| blk: {
                telemetry.log(.warn, "session", .{}, "history cache rebuild-open failed id={s} err={s}", .{ writable.session_id, @errorName(err) });
                break :blk null;
            };
        conversation_writer = ConversationWriter.initWithReplayScan(
            alloc,
            event_file,
            &replay_scan,
            &source.?,
            if (snapshot_writer) |*writer| writer else null,
        ) catch |err| {
            if (snapshot_writer) |*writer| writer.finalize();
            snapshot_writer = null;
            source.?.deinit(alloc);
            source = null;
            if (err == error.OutOfMemory) {
                event_file.close(io_mod.getIo());
                return err;
            }
            if (used_cache) {
                // A cache-backed scan failure is a cache problem, not a log
                // problem: drop the cache and retry from the raw log once.
                // The scan state observed partial cache frames, so it must be
                // reset or the retry's first log frame fails seq continuity.
                // The spent flag makes termination structural even when the
                // delete itself fails and the next open verifies again.
                telemetry.log(.warn, "session", .{}, "history cache scan rejected id={s} err={s}; rebuilding from log", .{ writable.session_id, @errorName(err) });
                history_snapshot.deleteForRebuild(&writable.dir);
                replay_scan = .{};
                cache_retry_spent = true;
                continue;
            }
            event_file.close(io_mod.getIo());
            return err;
        };
        break;
    }
    var frames = &source.?;
    errdefer frames.deinit(alloc);
    // The cache is written only by the open-time scan tee; nothing appends at
    // commit time, so the tee writer is finalized here and no writer state
    // leaks into the session writer.
    if (snapshot_writer) |*writer| writer.finalize();
    snapshot_writer = null;
    errdefer conversation_writer.deinit();
    conversation_writer.tree_dir = writable.dir;
    conversation_writer.meta_dir = writable.dir;
    conversation_writer.tree_revision = (try session_tree.revision(&writable.dir)) orelse 0;
    if (conversation_writer.turn_open) {
        var recovery = try loadConversationRecoveryCheckpoint(
            alloc,
            &writable.dir,
            conversation_writer.last_seq,
        );
        defer if (recovery) |*checkpoint| checkpoint.deinit(alloc);
        if (recovery == null) {
            const interrupted: session_event.ConversationEvent = .{
                .interrupted = .{ .reason = .failed },
            };
            const offset = conversation_writer.committed_bytes;
            _ = try conversation_writer.append(alloc, io_mod.milliTimestamp(), interrupted);
            try replay_scan.observe(offset, conversation_writer.last_seq, interrupted);
            if (frames.immutable_log) {
                frames.log_file = conversation_writer.file;
                frames.log_length = conversation_writer.committed_bytes;
                frames.reader = null;
            }
        }
    }
    const replay_window = try replay_scan.finish(alloc, frames);
    var state = (try load_conversation_state_at_boundary(
        alloc,
        &writable.dir,
        writable.session_id,
        null,
        replay_window,
        null,
        frames,
    )) orelse return error.InvalidSessionMetadata;
    errdefer state.deinit(alloc);
    if (state.recovery_checkpoint) |checkpoint| {
        if (checkpoint.cause == .compaction_prepared) {
            // This checkpoint records completed source, not permission to run
            // captured work. Make it ordinary interrupted history before a new
            // prompt can replace the recovery slot. Sequence binding makes a
            // crash after this append safe even if sidecar cleanup did not run.
            const timestamp = io_mod.milliTimestamp();
            try appendPersistedHistoryTurn(
                alloc,
                &writable.dir,
                &conversation_writer,
                timestamp,
                checkpoint.interruptedTurn(),
            );
            writeConversationRecoveryState(alloc, &writable.dir, null, conversation_writer.last_seq, .{}) catch |err| {
                telemetry.log(.err, "session", .{}, "compaction source committed but recovery cleanup failed err={s}", .{@errorName(err)});
            };
            if (frames.immutable_log) {
                frames.log_file = conversation_writer.file;
                frames.log_length = conversation_writer.committed_bytes;
                frames.reader = null;
            }
            var restored = (try load_conversation_state_at_boundary(alloc, &writable.dir, writable.session_id, null, null, null, frames)) orelse return error.InvalidSessionMetadata;
            restored.updated_at_ms = timestamp;
            state.deinit(alloc);
            state = restored;
            telemetry.event(.info, "session", "compaction_source_restored", .{}, "session={s} through_seq={d}", .{ writable.session_id, conversation_writer.last_seq });
        }
    }
    const active_id = try mem_utils.dupe(alloc, writable.session_id);
    errdefer mem_utils.free(alloc, active_id);
    const generation = randomIdentifier();
    const position = CommitPosition{
        .log_generation = generation,
        .through_seq = conversation_writer.last_seq,
        .through_event_id = randomIdentifier(),
        .through_event_log_bytes = conversation_writer.committed_bytes,
    };
    frames.deinit(alloc);
    conversation_writer.refreshDiscoveryProjection(alloc);
    const result = LoadedWritableSession{
        .active_id = active_id,
        .state = state,
        .conversation_writer = conversation_writer,
        .log = writable.*,
        .position = position,
    };
    writable.* = undefined;
    return result;
}

/// One replay frame regardless of origin. Snapshot frames carry their verified
/// decoded envelope; log frames decode the JSON line as before.
const HistoryFrame = struct {
    log_offset: u64,
    log_bytes: u32,
    line_crc: u32,
    envelope: session_event.ConversationEnvelope,

    fn nextOffset(self: HistoryFrame) u64 {
        return self.log_offset + self.log_bytes;
    }
};

/// Serves replay frames from the verified snapshot prefix, then the log
/// suffix. When no usable snapshot exists, serves the whole log. Never writes;
/// callers on writable paths decide whether to rebuild or extend the cache.
const HistoryFrameSource = struct {
    log_file: std.Io.File,
    log_length: u64,
    immutable_log: bool = false,
    memory_bytes: ?[]const u8 = null,
    /// Fixed read boundary for recovery loads; null follows the physical
    /// length so later passes see frames appended after the source opened.
    limit: ?u64 = null,
    /// Borrowed user metadata sidecar; null replays frames as recorded.
    meta: ?*const session_user_meta.Index = null,
    verified: ?history_snapshot.Verified = null,
    cursor: history_snapshot.Cursor = undefined,
    buffer: [8192]u8 = undefined,
    reader: ?std.Io.File.Reader = null,
    log_next: u64 = 0,
    /// Cache-file offset of the last frame served from the snapshot, null when
    /// the last frame came from the log. The writable scan uses this to mirror
    /// log truncations into the cache.
    last_frame_snapshot_file_offset: ?u64 = null,

    /// Verifies the snapshot against the already-open log file and prepares a
    /// merged source. Pure log when the cache is absent or invalid.
    fn open(
        alloc: Allocator,
        dir: *io_mod.VerifiedDir,
        session_id: []const u8,
        log_file: std.Io.File,
        log_length: u64,
    ) !HistoryFrameSource {
        var source = HistoryFrameSource{ .log_file = log_file, .log_length = log_length };
        // Linear caches do not bind to a tree generation. Never use one across
        // branches even when equal-length suffixes happen to have identical CRCs.
        if (try session_tree.revision(dir) != null) {
            source.immutable_log = true;
            return source;
        }
        if (history_snapshot.openAndVerify(alloc, dir, session_id, log_file, log_length) catch |err| blk: {
            telemetry.log(.err, "session", .{}, "history cache verify failed id={s} err={s}", .{ session_id, @errorName(err) });
            break :blk null;
        }) |verified| {
            source.verified = verified;
            source.cursor = .{ .file = verified.file, .frames = verified.frames };
            source.log_next = verified.covered_log_bytes;
        }
        return source;
    }

    fn deinit(self: *HistoryFrameSource, alloc: Allocator) void {
        if (self.verified) |*verified| verified.deinit(alloc);
        self.* = undefined;
    }

    /// Drops the cache portion after a cache-sourced failure; the source
    /// becomes pure log. Callers then reset() and replay from the log.
    fn verified_cleanup(self: *HistoryFrameSource, alloc: Allocator) void {
        if (self.verified) |*verified| verified.deinit(alloc);
        self.verified = null;
        self.cursor = undefined;
        self.reader = null;
        self.log_next = 0;
        self.last_frame_snapshot_file_offset = null;
    }

    fn coveredLogBytes(self: *const HistoryFrameSource) u64 {
        return if (self.verified) |*verified| verified.covered_log_bytes else 0;
    }

    /// Re-stats the log so a pass that follows an open-time truncation or a
    /// recovery append reads the current file, not the length captured at open.
    fn refresh(self: *HistoryFrameSource) !void {
        if (self.memory_bytes) |bytes| {
            self.log_length = bytes.len;
            return;
        }
        const physical = try self.log_file.length(io_mod.getIo());
        self.log_length = if (self.limit) |limit| @min(physical, limit) else physical;
    }

    /// Repositions the source at the frame starting at `log_offset`.
    fn seekLogOffset(self: *HistoryFrameSource, log_offset: u64) !void {
        try self.refresh();
        if (self.verified) |*verified| {
            if (log_offset < verified.covered_log_bytes) {
                try self.cursor.seekLogOffset(log_offset);
                self.log_next = verified.covered_log_bytes;
                self.reader = null;
                return;
            }
            self.cursor.index = verified.frames.len;
        }
        if (log_offset > self.log_length) return error.InvalidConversationFrame;
        self.log_next = log_offset;
        self.reader = null;
    }

    fn reset(self: *HistoryFrameSource) void {
        if (self.verified != null) self.cursor.reset();
        self.reader = null;
        self.last_frame_snapshot_file_offset = null;
        self.refresh() catch |err| {
            telemetry.log(.err, "session", .{}, "history source refresh failed err={s}; keeping stale length", .{@errorName(err)});
        };
        self.log_next = self.coveredLogBytes();
    }

    /// Returns the next frame in log order, or null at the end. Decoded memory
    /// is owned by `arena`.
    fn next(self: *HistoryFrameSource, arena: Allocator) !?HistoryFrame {
        if (self.verified) |*verified| {
            if (self.cursor.index < verified.frames.len) {
                const meta = verified.frames[self.cursor.index];
                const envelope = (try self.cursor.next(arena)) orelse return error.InvalidCache;
                self.last_frame_snapshot_file_offset = meta.file_offset;
                return .{
                    .log_offset = meta.log_offset,
                    .log_bytes = meta.log_bytes,
                    .line_crc = meta.line_crc,
                    .envelope = envelope,
                };
            }
        }
        self.last_frame_snapshot_file_offset = null;
        return self.nextFromLog(arena);
    }

    fn nextFromLog(self: *HistoryFrameSource, arena: Allocator) !?HistoryFrame {
        if (self.log_next >= self.log_length) return null;
        if (self.memory_bytes != null) {
            const frame = try self.readMemoryFrame(arena, self.log_next) orelse return null;
            self.log_next = frame.nextOffset();
            return frame;
        }
        if (self.reader == null) {
            self.reader = self.log_file.reader(io_mod.getIo(), &self.buffer);
            self.reader.?.pos = self.log_next;
        }
        const frame_offset = self.log_next;
        const line = (try session_replay.readBufferedLine(arena, &self.reader.?, self.log_length, null)) orelse return null;
        self.log_next = line.next_offset;
        const decoded = try session_event.decodeConversationFrame(arena, line.bytes);
        return .{
            .log_offset = frame_offset,
            .log_bytes = @intCast(line.bytes.len),
            .line_crc = std.hash.Crc32.hash(line.bytes),
            .envelope = decoded.value,
        };
    }

    /// Reads exactly the frame starting at `log_offset`.
    fn readAtLogOffset(self: *HistoryFrameSource, arena: Allocator, log_offset: u64) !?HistoryFrame {
        try self.refresh();
        if (self.memory_bytes != null) return self.readMemoryFrame(arena, log_offset);
        if (self.verified) |*verified| {
            if (log_offset < verified.covered_log_bytes) {
                var probe = self.cursor;
                try probe.seekLogOffset(log_offset);
                const meta = probe.frames[probe.index];
                const envelope = (try probe.next(arena)) orelse return error.InvalidCache;
                return .{
                    .log_offset = meta.log_offset,
                    .log_bytes = meta.log_bytes,
                    .line_crc = meta.line_crc,
                    .envelope = envelope,
                };
            }
        }
        const line = (try session_replay.readLineAt(arena, self.log_file, log_offset, self.log_length)) orelse return null;
        const decoded = try session_event.decodeConversationFrame(arena, line.bytes);
        return .{
            .log_offset = log_offset,
            .log_bytes = @intCast(line.bytes.len),
            .line_crc = std.hash.Crc32.hash(line.bytes),
            .envelope = decoded.value,
        };
    }

    fn readMemoryFrame(self: *const HistoryFrameSource, arena: Allocator, log_offset: u64) !?HistoryFrame {
        const bytes = self.memory_bytes.?;
        const start = std.math.cast(usize, log_offset) orelse return error.InvalidConversationFrame;
        if (start >= bytes.len) return null;
        const newline = std.mem.findScalarPos(u8, bytes, start, '\n') orelse return error.TruncatedEventFrame;
        const line = bytes[start .. newline + 1];
        const decoded = try session_event.decodeConversationFrame(arena, line);
        return .{ .log_offset = log_offset, .log_bytes = std.math.cast(u32, line.len) orelse return error.EventFrameTooLarge, .line_crc = std.hash.Crc32.hash(line), .envelope = decoded.value };
    }
};

fn replayConversationHistory(
    alloc: Allocator,
    source: *HistoryFrameSource,
    conversation_seq: *u64,
    open_work_id: *?[]u8,
    replay_window: ?ConversationReplayWindow,
) ![]session.HistoryTurn {
    const window = replay_window orelse try findConversationReplayWindow(alloc, source);
    conversation_seq.* = window.last_complete_seq;
    var history: std.ArrayList(session.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| session.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    var turn = ConversationTurnBuilder.init(alloc);
    turn.meta = source.meta;
    defer turn.deinit();
    var frame_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(frame_arena);
    if (window.checkpoint_offset) |checkpoint_offset| {
        const frame = (try source.readAtLogOffset(frame_arena.allocator(), checkpoint_offset)) orelse return error.InvalidConversationFrame;
        const checkpoint = frame.envelope.event.context_checkpoint;
        const summary = try mem_utils.dupe(alloc, checkpoint.summary);
        errdefer mem_utils.free(alloc, summary);
        const frames = try types.dupeImageAttachmentSlice(alloc, checkpoint.frames);
        errdefer types.freeImageAttachmentSlice(alloc, frames);
        const archive = if (checkpoint.snapcompact_archive) |value| try types.dupeSnapcompactArchive(alloc, value) else null;
        errdefer if (archive) |value| types.freeSnapcompactArchive(alloc, value);
        try history.append(alloc, .{ .compacted_summary = .{
            .summary = summary,
            .removed_turn_count = window.prior_turn_count,
            .compaction_count = window.compaction_count,
            .root_user_messages_complete = false,
            .permission_feedback_complete = false,
            .frames = frames,
            .snapcompact_archive = archive,
        } });
    }
    if (window.active_user_offset) |user_offset| {
        const frame = (try source.readAtLogOffset(frame_arena.allocator(), user_offset)) orelse
            return error.InvalidConversationFrame;
        if (frame.envelope.event != .user) return error.InvalidConversationFrame;
        try turn.beginAtFrame(frame.envelope.event.user, frame.envelope.timestamp_ms);
    }
    var checkpoint_turn_open = window.active_user_offset != null;
    var pending_active_tool_steps: usize = 0;
    try source.seekLogOffset(window.offset);
    while (true) {
        const frame = source.next(frame_arena.allocator()) catch |err| switch (err) {
            error.TruncatedEventFrame => break,
            else => return err,
        } orelse break;
        switch (frame.envelope.event) {
            .user => |value| {
                pending_active_tool_steps = 0;
                try turn.beginAtFrame(value, frame.envelope.timestamp_ms);
            },
            .assistant => |value| try turn.appendAssistantAtFrame(value, frame.envelope.timestamp_ms),
            .tool_call => |value| try turn.appendToolCallAtFrame(value, frame.envelope.timestamp_ms),
            .tool_result => |value| try turn.appendToolResult(value),
            .steering => |value| try turn.appendSteeringAtFrame(value, frame.envelope.timestamp_ms),
            .cot_review => |value| try turn.appendCotReview(value),
            .turn_completed => |value| {
                var boundary = value;
                var before_checkpoint = false;
                // Retained terminal records before the selected checkpoint
                // cannot repin its fresh prefix. Strip before allocating.
                if (window.checkpoint_offset) |offset| {
                    if (frame.log_offset < offset) {
                        boundary.conversation_pins = null;
                        before_checkpoint = true;
                    }
                }
                const completed = try turn.finishAssistant(boundary);
                checkpoint_turn_open = false;
                errdefer session.freeHistoryTurn(alloc, completed);
                try history.append(alloc, completed);
                if (before_checkpoint) {
                    history.items[0].compacted_summary.retained_turn_count += 1;
                } else if (pending_active_tool_steps > 0) {
                    history.items[0].compacted_summary.retained_active_tool_steps = pending_active_tool_steps;
                    pending_active_tool_steps = 0;
                }
            },
            .interrupted => |value| {
                var boundary = value;
                var before_checkpoint = false;
                if (window.checkpoint_offset) |offset| {
                    if (frame.log_offset < offset) {
                        boundary.conversation_pins = null;
                        before_checkpoint = true;
                    }
                }
                const completed = try turn.finishInterrupted(boundary);
                checkpoint_turn_open = false;
                errdefer session.freeHistoryTurn(alloc, completed);
                try history.append(alloc, completed);
                if (before_checkpoint) {
                    history.items[0].compacted_summary.retained_turn_count += 1;
                } else if (pending_active_tool_steps > 0) {
                    history.items[0].compacted_summary.retained_active_tool_steps = pending_active_tool_steps;
                    pending_active_tool_steps = 0;
                }
            },
            .context_checkpoint => {
                try turn.finishStandalone();
                checkpoint_turn_open = turn.user != null;
                if (window.checkpoint_offset) |offset| {
                    if (frame.log_offset == offset and turn.user != null) {
                        pending_active_tool_steps = turn.steps.items.len;
                    }
                }
            },
        }
        _ = frame_arena.reset(.retain_capacity);
    }
    // A concurrent writer may have exposed a complete-record prefix of its
    // final batched turn before sync. The next writable open truncates that
    // incomplete turn; read-only replay returns the preceding complete turns.
    const completed = try history.toOwnedSlice(alloc);
    if (checkpoint_turn_open) {
        if (turn.user) |*user| {
            open_work_id.* = user.work_id;
            user.work_id = null;
        }
    }
    return completed;
}

/// Reads complete canonical turns while retaining only the turn being built.
/// Each returned turn is owned by the caller.
pub const ConversationHistoryReader = struct {
    alloc: Allocator,
    file: std.Io.File,
    reader: std.Io.File.Reader,
    length: u64,
    offset: u64 = 0,
    turn_start: u64 = 0,
    has_checkpoint: bool = false,
    /// Full-archive visitors also receive each context checkpoint as a
    /// compacted_summary turn at its log position. Indexed paging leaves this
    /// off: its offsets and history_len count canonical turns only.
    yield_checkpoints: bool = false,
    completed_turns: usize = 0,
    compaction_count: usize = 0,
    builder: ConversationTurnBuilder,
    /// Owned only when init loaded it from the session directory.
    owned_meta: ?*session_user_meta.Index = null,

    /// Borrows buffer until deinit; owns the opened file, sidecar and current turn.
    pub fn init(alloc: Allocator, dir: *io_mod.VerifiedDir, buffer: []u8) !ConversationHistoryReader {
        var file = try openManagedFile(dir, events_file, .read_only);
        errdefer file.close(io_mod.getIo());
        const length = try file.length(io_mod.getIo());
        const meta = try alloc.create(session_user_meta.Index);
        errdefer alloc.destroy(meta);
        meta.* = try session_user_meta.Index.load(alloc, dir);
        var reader = initFile(alloc, file, buffer, length, meta);
        reader.owned_meta = meta;
        return reader;
    }

    // Borrows file and meta. These internal readers release only their builder.
    fn initFile(alloc: Allocator, file: std.Io.File, buffer: []u8, length: u64, meta: ?*const session_user_meta.Index) ConversationHistoryReader {
        var builder = ConversationTurnBuilder.init(alloc);
        builder.meta = meta;
        return .{
            .alloc = alloc,
            .file = file,
            .length = length,
            .reader = file.reader(io_mod.getIo(), buffer),
            .builder = builder,
        };
    }

    pub fn deinit(self: *ConversationHistoryReader) void {
        self.builder.deinit();
        if (self.owned_meta) |meta| {
            meta.deinit();
            self.alloc.destroy(meta);
        }
        self.file.close(io_mod.getIo());
        self.* = undefined;
    }

    pub fn next(self: *ConversationHistoryReader) !?session.HistoryTurn {
        while (self.offset < self.length) {
            const line = session_replay.readBufferedLine(self.alloc, &self.reader, self.length, null) catch |err| switch (err) {
                error.TruncatedEventFrame => return null,
                else => return err,
            } orelse return null;
            defer mem_utils.free(self.alloc, line.bytes);
            var decoded = try session_event.decodeConversationFrame(self.alloc, line.bytes);
            defer decoded.deinit();
            const completed: ?session.HistoryTurn = switch (decoded.value.event) {
                .user => |value| blk: {
                    try self.builder.beginAtFrame(value, decoded.value.timestamp_ms);
                    self.turn_start = self.offset;
                    break :blk null;
                },
                .assistant => |value| blk: {
                    try self.builder.appendAssistantAtFrame(value, decoded.value.timestamp_ms);
                    break :blk null;
                },
                .tool_call => |value| blk: {
                    try self.builder.appendToolCallAtFrame(value, decoded.value.timestamp_ms);
                    break :blk null;
                },
                .tool_result => |value| blk: {
                    try self.builder.appendToolResult(value);
                    break :blk null;
                },
                .steering => |value| blk: {
                    try self.builder.appendSteeringAtFrame(value, decoded.value.timestamp_ms);
                    break :blk null;
                },
                .cot_review => |value| blk: {
                    try self.builder.appendCotReview(value);
                    break :blk null;
                },
                .turn_completed => |value| try self.builder.finishAssistant(value),
                .interrupted => |value| try self.builder.finishInterrupted(value),
                .context_checkpoint => |value| blk: {
                    if (self.builder.calls.items.len != 0 or self.builder.results.items.len != 0) {
                        return error.InvalidConversationFrame;
                    }
                    try self.builder.finishStandalone();
                    self.has_checkpoint = true;
                    if (!self.yield_checkpoints) break :blk null;
                    self.compaction_count += 1;
                    const summary = try mem_utils.dupe(self.alloc, value.summary);
                    errdefer mem_utils.free(self.alloc, summary);
                    const frames = try types.dupeImageAttachmentSlice(self.alloc, value.frames);
                    errdefer types.freeImageAttachmentSlice(self.alloc, frames);
                    break :blk .{ .compacted_summary = .{
                        .summary = summary,
                        .frames = frames,
                        .snapcompact_archive = if (value.snapcompact_archive) |archive| try types.dupeSnapcompactArchive(self.alloc, archive) else null,
                        .removed_turn_count = self.completed_turns,
                        .compaction_count = self.compaction_count,
                        .root_user_messages_complete = false,
                        .permission_feedback_complete = false,
                    } };
                },
            };
            self.offset = line.next_offset;
            if (completed) |turn| {
                if (turn != .compacted_summary) self.completed_turns += 1;
                return turn;
            }
        }
        return null;
    }
};

const ConversationHistoryRevision = struct {
    tree: u64,
    stat: std.Io.File.Stat,

    fn matches(self: ConversationHistoryRevision, other: ConversationHistoryRevision) bool {
        // Reclamation unlinks old immutable generations, changing ctime but
        // not the bytes owned by an already-pinned descriptor.
        return self.tree == other.tree and self.stat.inode == other.stat.inode and
            self.stat.size == other.stat.size and self.stat.mtime.nanoseconds == other.stat.mtime.nanoseconds and
            (self.tree != 0 or self.stat.ctime.nanoseconds == other.stat.ctime.nanoseconds);
    }
};

/// Root-owned, single-session cache: paging never retains decoded turns or an
/// open descriptor between requests. Store copies share this owner, not their
/// request allocators; switching sessions releases the previous offset table.
/// Linear appends, repair truncations and rollback writes invalidate through
/// the file stamp; immutable tree logs additionally bind to the pinned revision.
pub const ConversationHistoryCache = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    session_id: ?[]u8 = null,
    revision: ?ConversationHistoryRevision = null,
    offsets: std.ArrayList(u64) = .empty,
    history_len: usize = 0,
    validation_error: ?error{ InvalidConversationFrame, ConversationSizeOverflow } = null,
    has_checkpoint: bool = false,

    pub fn deinit(self: *ConversationHistoryCache) void {
        if (self.session_id) |id| mem_utils.free(self.alloc, id);
        self.offsets.deinit(self.alloc);
        self.* = undefined;
    }

    /// Pins a log and holds the cache lock until the returned view is deinit'd.
    /// Only the first open for a revision replays it; pages seek to a user frame.
    pub fn open(self: *ConversationHistoryCache, alloc: Allocator, dir: *io_mod.VerifiedDir, session_id: []const u8) !IndexedConversationHistory {
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        const pinned = try session_tree.pin_events(dir, .read_only);
        errdefer pinned.file.close(io_mod.getIo());
        const stamp = ConversationHistoryRevision{ .tree = pinned.revision orelse 0, .stat = try pinned.file.stat(io_mod.getIo()) };
        if (stamp.stat.kind != .file or stamp.stat.nlink > 1) return error.SessionPathUnsafe;
        const same_session = if (self.session_id) |id| std.mem.eql(u8, id, session_id) else false;
        const same_revision = if (self.revision) |previous| previous.matches(stamp) else false;
        if (!same_session or !same_revision) {
            self.revision = null;
            self.offsets.deinit(self.alloc);
            self.offsets = .empty;
            self.validation_error = null;
            if (!same_session) {
                const owned_id = try mem_utils.dupe(self.alloc, session_id);
                if (self.session_id) |id| mem_utils.free(self.alloc, id);
                self.session_id = owned_id;
            }
            var buffer: [8192]u8 = undefined;
            var reader = ConversationHistoryReader.initFile(alloc, pinned.file, &buffer, stamp.stat.size, null);
            defer reader.builder.deinit();
            // Reuse canonical turn validation, including checkpoints in an open
            // turn. The offset stays at that turn's user, never its checkpoint.
            while (true) {
                const turn = (reader.next() catch |err| switch (err) {
                    error.InvalidConversationFrame => {
                        self.validation_error = error.InvalidConversationFrame;
                        break;
                    },
                    error.ConversationSizeOverflow => {
                        self.validation_error = error.ConversationSizeOverflow;
                        break;
                    },
                    else => return err,
                }) orelse break;
                defer session.freeHistoryTurn(alloc, turn);
                try self.offsets.append(self.alloc, reader.turn_start);
            }
            self.history_len = self.offsets.items.len;
            if (self.validation_error != null) {
                // Classification has always decoded the whole log, but range
                // replay validates turn structure only up to its end cursor.
                // Count the remaining records without hiding decode failures;
                // retain the structural error for ranges crossing this point.
                reader.reader = pinned.file.reader(io_mod.getIo(), &buffer);
                reader.reader.pos = reader.offset;
                while (reader.offset < reader.length) {
                    const line = session_replay.readBufferedLine(alloc, &reader.reader, reader.length, null) catch |err| switch (err) {
                        error.TruncatedEventFrame => break,
                        else => return err,
                    } orelse break;
                    defer mem_utils.free(alloc, line.bytes);
                    var decoded = try session_event.decodeConversationFrame(alloc, line.bytes);
                    defer decoded.deinit();
                    switch (decoded.value.event) {
                        .turn_completed, .interrupted => self.history_len = std.math.add(usize, self.history_len, 1) catch return error.InvalidSessionFormat,
                        .context_checkpoint => reader.has_checkpoint = true,
                        else => {},
                    }
                    reader.offset = line.next_offset;
                }
            }
            if (!stamp.matches(.{ .tree = stamp.tree, .stat = try pinned.file.stat(io_mod.getIo()) })) return error.StaleHistoryPageCursor;
            self.has_checkpoint = reader.has_checkpoint or pinned.revision != null;
            self.revision = stamp;
        }
        var meta = try session_user_meta.Index.load(self.alloc, dir);
        errdefer meta.deinit();
        return .{
            .cache = self,
            .file = pinned.file,
            .meta = meta,
            .stamp = stamp,
            .history_len = self.history_len,
            .tree_revision = stamp.tree,
            .modified_at_ms = std.math.cast(i64, @divFloor(stamp.stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse std.math.maxInt(i64),
            .has_checkpoint = self.has_checkpoint,
        };
    }
};

pub const IndexedConversationHistory = struct {
    cache: *ConversationHistoryCache,
    file: std.Io.File,
    meta: session_user_meta.Index,
    stamp: ConversationHistoryRevision,
    history_len: usize,
    tree_revision: u64,
    modified_at_ms: i64,
    has_checkpoint: bool,

    pub fn deinit(self: *IndexedConversationHistory) void {
        self.meta.deinit();
        self.file.close(io_mod.getIo());
        self.cache.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }

    /// Returns caller-owned turns, ignoring incomplete tails and checkpoint
    /// records exactly like ConversationHistoryReader. Only the page is decoded.
    pub fn loadRange(self: *IndexedConversationHistory, alloc: Allocator, start: usize, end: usize) ![]session.HistoryTurn {
        if (start > end) return error.InvalidHistoryPageCursor;
        if (self.cache.validation_error) |err| {
            if (end > self.cache.offsets.items.len) return err;
        }
        if (start >= self.history_len or start == end) return alloc.alloc(session.HistoryTurn, 0);
        var buffer: [8192]u8 = undefined;
        var reader = ConversationHistoryReader.initFile(alloc, self.file, &buffer, self.stamp.stat.size, &self.meta);
        defer reader.builder.deinit();
        reader.offset = self.cache.offsets.items[start];
        reader.reader.pos = reader.offset;
        var turns: std.ArrayList(session.HistoryTurn) = .empty;
        errdefer {
            for (turns.items) |turn| session.freeHistoryTurn(alloc, turn);
            turns.deinit(alloc);
        }
        const count = @min(end, self.history_len) - start;
        try turns.ensureTotalCapacity(alloc, count);
        for (0..count) |_| {
            const turn = (try reader.next()) orelse return error.StaleHistoryPageCursor;
            turns.appendAssumeCapacity(turn);
        }
        if (!self.stamp.matches(.{ .tree = self.stamp.tree, .stat = try self.file.stat(io_mod.getIo()) })) {
            self.cache.revision = null;
            return error.StaleHistoryPageCursor;
        }
        return turns.toOwnedSlice(alloc);
    }
};

/// One-shot range read. Repeated pagination uses Root.history_cache so the
/// revision-checked offset table outlives individual requests.
pub fn loadConversationHistoryRange(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    start: usize,
    end: usize,
) ![]session.HistoryTurn {
    if (start > end) return error.InvalidHistoryPageCursor;
    var buffer: [8192]u8 = undefined;
    var reader = try ConversationHistoryReader.init(alloc, dir, &buffer);
    defer reader.deinit();
    var turns: std.ArrayList(session.HistoryTurn) = .empty;
    errdefer {
        for (turns.items) |turn| session.freeHistoryTurn(alloc, turn);
        turns.deinit(alloc);
    }
    var turn_index: usize = 0;
    while (turn_index < end) : (turn_index += 1) {
        const turn = (try reader.next()) orelse break;
        if (turn_index >= start) {
            errdefer session.freeHistoryTurn(alloc, turn);
            try turns.append(alloc, turn);
        } else {
            session.freeHistoryTurn(alloc, turn);
        }
    }
    return turns.toOwnedSlice(alloc);
}

test "history index preserves range scoped validation of a malformed turn tail" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const bytes =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"valid\"}") ++
        session_event.testFrame(2, 1, "\"turn_completed\":{}") ++
        session_event.testFrame(3, 1, "\"assistant\":{\"text\":\"no user\"}") ++
        session_event.testFrame(4, 1, "\"turn_completed\":{}");
    try io_mod.durableReplaceVerified(alloc, &dir, events_file, bytes);
    var cache = ConversationHistoryCache{ .alloc = alloc };
    defer cache.deinit();
    for (0..2) |_| {
        var history = try cache.open(alloc, &dir, "invalid-tail");
        defer history.deinit();
        try std.testing.expectEqual(@as(usize, 2), history.history_len);
        const page = try history.loadRange(alloc, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, page);
        const streamed = try loadConversationHistoryRange(alloc, &dir, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, streamed);
        try std.testing.expectEqualStrings(streamed[0].assistant.user.text, page[0].assistant.user.text);
        try std.testing.expectError(error.InvalidConversationFrame, history.loadRange(alloc, 1, 2));
        try std.testing.expectError(error.InvalidConversationFrame, loadConversationHistoryRange(alloc, &dir, 1, 2));
    }
}

test "history index seeks late pages and reuses one scan per revision" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const file = try createManagedFile(&dir, events_file);
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    for (0..8) |i| {
        var prompt: [32]u8 = undefined;
        try writer.appendHistoryTurn(alloc, 10, .{ .assistant = .{
            .user = .{ .text = try std.fmt.bufPrint(&prompt, "turn-{d}", .{i}), .skills = &.{ "review", "zig" }, .presentation_id = "queued:1", .root_turn_id = 42 },
            .assistant = @constCast("answer"),
        } });
    }
    var cache = ConversationHistoryCache{ .alloc = alloc };
    defer cache.deinit();
    for (0..2) |_| {
        var history = try cache.open(alloc, &dir, "pages");
        defer history.deinit();
        const page = try history.loadRange(alloc, 5, 8);
        defer session.freeHistoryTurnSlice(alloc, page);
        try std.testing.expectEqual(@as(usize, 8), history.history_len);
        try std.testing.expectEqual(@as(usize, 3), page.len);
        try std.testing.expectEqualStrings("turn-5", page[0].assistant.user.text);
        try std.testing.expectEqualStrings("turn-7", page[2].assistant.user.text);
        for (page) |turn| {
            try std.testing.expectEqual(@as(usize, 2), turn.assistant.user.skills.len);
            try std.testing.expectEqualStrings("review", turn.assistant.user.skills[0]);
            try std.testing.expectEqualStrings("zig", turn.assistant.user.skills[1]);
            try std.testing.expectEqualStrings("queued:1", turn.assistant.user.presentation_id.?);
            try std.testing.expectEqual(@as(?u64, 42), turn.assistant.user.root_turn_id);
        }
    }
    try writer.appendHistoryTurn(alloc, 11, .{ .assistant = .{
        .user = .{ .text = @constCast("appended") },
        .assistant = @constCast("answer"),
    } });
    var history = try cache.open(alloc, &dir, "pages");
    defer history.deinit();
    const page = try history.loadRange(alloc, 8, 200);
    defer session.freeHistoryTurnSlice(alloc, page);
    try std.testing.expectEqual(@as(usize, 1), page.len);
    try std.testing.expectEqualStrings("appended", page[0].assistant.user.text);
    const empty = try history.loadRange(alloc, 8, 8);
    defer session.freeHistoryTurnSlice(alloc, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.InvalidHistoryPageCursor, history.loadRange(alloc, 9, 8));
}

test "history index keeps checkpoint-spanning interrupted turns and ignores crash tails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    var writer = try ConversationWriter.init(alloc, try createManagedFile(&dir, events_file));
    var writer_owned = true;
    defer if (writer_owned) writer.deinit();
    try writer.appendHistoryTurn(alloc, 10, .{ .assistant = .{
        .user = .{ .text = @constCast("first") },
        .assistant = @constCast("answer"),
    } });
    _ = try writer.append(alloc, 11, .{ .user = .{ .text = "interrupted" } });
    _ = try writer.append(alloc, 11, .{ .assistant = .{ .text = "before checkpoint" } });
    _ = try writer.append(alloc, 11, .{ .context_checkpoint = .{ .covers_through_seq = 3, .summary = "summary" } });
    _ = try writer.append(alloc, 11, .{ .interrupted = .{ .reason = .failed, .partial_text = "partial" } });
    const complete_bytes = writer.committed_bytes;
    _ = try writer.append(alloc, 12, .{ .user = .{ .text = "unfinished" } });
    try writer.file.writePositionalAll(std.testing.io, "{", writer.committed_bytes);
    var cache = ConversationHistoryCache{ .alloc = alloc };
    defer cache.deinit();
    {
        var history = try cache.open(alloc, &dir, "crash");
        defer history.deinit();
        const page = try history.loadRange(alloc, 1, 3);
        defer session.freeHistoryTurnSlice(alloc, page);
        try std.testing.expectEqual(@as(usize, 2), history.history_len);
        try std.testing.expectEqual(@as(usize, 1), page.len);
        try std.testing.expectEqualStrings("interrupted", page[0].interrupted.user.text);
        try std.testing.expectEqualStrings("partial", page[0].interrupted.assistant.?);
        try std.testing.expectEqualStrings("before checkpoint", page[0].interrupted.execution.tool_steps[0].assistant.?);
    }
    writer.deinit();
    writer_owned = false;
    var resumed = try ConversationWriter.init(alloc, try openManagedFile(&dir, events_file, .read_write));
    defer resumed.deinit();
    try std.testing.expectEqual(complete_bytes, resumed.committed_bytes);
    {
        var history = try cache.open(alloc, &dir, "crash");
        defer history.deinit();
        try std.testing.expectEqual(@as(usize, 2), history.history_len);
    }
    try resumed.file.setLength(std.testing.io, 0);
    var empty = try cache.open(alloc, &dir, "crash");
    defer empty.deinit();
    const page = try empty.loadRange(alloc, 1, 3);
    defer session.freeHistoryTurnSlice(alloc, page);
    try std.testing.expectEqual(@as(usize, 0), page.len);
}

test "history index discards offsets observed before a failed append rollback" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    var writer = try ConversationWriter.init(alloc, try createManagedFile(&dir, events_file));
    defer writer.deinit();
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("committed") },
        .assistant = @constCast("answer"),
    } };
    try writer.appendHistoryTurn(alloc, 10, turn);
    var cache = ConversationHistoryCache{ .alloc = alloc };
    defer cache.deinit();
    {
        var history = try cache.open(alloc, &dir, "rollback");
        defer history.deinit();
        try std.testing.expectEqual(@as(usize, 1), history.history_len);
    }
    const Fault = struct {
        dir: *io_mod.VerifiedDir,
        cache: *ConversationHistoryCache,
        calls: usize = 0,

        fn sync(ctx: ?*anyopaque, file: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls == 1) {
                var exposed = try self.cache.open(std.testing.allocator, self.dir, "rollback");
                defer exposed.deinit();
                try std.testing.expectEqual(@as(usize, 2), exposed.history_len);
                return error.InjectedSyncFailure;
            }
            try io_mod.syncFile(file);
        }
    };
    var fault = Fault{ .dir = &dir, .cache = &cache };
    writer.test_sync_ops = .{ .ctx = &fault, .sync_file = Fault.sync };
    try std.testing.expectError(error.InjectedSyncFailure, writer.appendHistoryTurn(alloc, 11, turn));
    try std.testing.expectEqual(@as(usize, 2), fault.calls);
    var history = try cache.open(alloc, &dir, "rollback");
    defer history.deinit();
    const page = try history.loadRange(alloc, 0, 2);
    defer session.freeHistoryTurnSlice(alloc, page);
    try std.testing.expectEqual(@as(usize, 1), page.len);
}

test "history index invalidates equal length log replacement and cleans allocation failures" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const before =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"old\"}") ++
        session_event.testFrame(2, 1, "\"turn_completed\":{}");
    const after =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"new\"}") ++
        session_event.testFrame(2, 1, "\"turn_completed\":{}");
    try io_mod.durableReplaceVerified(alloc, &dir, events_file, before);
    var cache = ConversationHistoryCache{ .alloc = alloc };
    defer cache.deinit();
    {
        var history = try cache.open(alloc, &dir, "replacement");
        defer history.deinit();
        const page = try history.loadRange(alloc, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, page);
        try std.testing.expectEqualStrings("old", page[0].assistant.user.text);
    }
    try io_mod.durableReplaceVerified(alloc, &dir, events_file, after);
    {
        var history = try cache.open(alloc, &dir, "replacement");
        defer history.deinit();
        const page = try history.loadRange(alloc, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, page);
        try std.testing.expectEqualStrings("new", page[0].assistant.user.text);
    }
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, directory: *io_mod.VerifiedDir) !void {
            var owned = ConversationHistoryCache{ .alloc = a };
            defer owned.deinit();
            for ([_][]const u8{ "first", "first", "another" }) |id| {
                var history = try owned.open(a, directory, id);
                defer history.deinit();
                const page = try history.loadRange(a, 0, 1);
                defer session.freeHistoryTurnSlice(a, page);
                try std.testing.expectEqualStrings("new", page[0].assistant.user.text);
            }
        }
    }.check, .{&dir});
}

pub fn loadConversationArchive(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
) ![]session.HistoryTurn {
    var file = try openManagedFile(dir, events_file, .read_only);
    defer file.close(io_mod.getIo());
    const length = try file.length(io_mod.getIo());
    var meta = try session_user_meta.Index.load(alloc, dir);
    defer meta.deinit();
    var source = HistoryFrameSource{ .log_file = file, .log_length = length, .limit = length, .meta = &meta };
    if (readConversationMetadata(alloc, dir) catch |err| blk: {
        telemetry.log(.warn, "session", .{}, "history archive metadata read failed err={s}; reading log", .{@errorName(err)});
        break :blk null;
    }) |metadata| {
        defer metadata.deinit();
        const opened: ?HistoryFrameSource = HistoryFrameSource.open(alloc, dir, metadata.value.id, file, length) catch |err| blk: {
            telemetry.log(.err, "session", .{}, "history cache archive open failed err={s}; reading log", .{@errorName(err)});
            break :blk null;
        };
        if (opened) |with_cache| {
            if (with_cache.verified != null) {
                // Keep the load bounded at open time, matching the raw-log path.
                var bounded = with_cache;
                bounded.limit = length;
                bounded.meta = &meta;
                source = bounded;
            }
        }
    }
    defer source.deinit(alloc);
    return load_conversation_archive_from_source(alloc, &source, false) catch |err| {
        if (err == error.OutOfMemory or source.verified == null) return err;
        telemetry.log(.warn, "session", .{}, "history cache archive rejected err={s}; reading log", .{@errorName(err)});
        source.verified_cleanup(alloc);
        source.reset();
        return load_conversation_archive_from_source(alloc, &source, false);
    };
}

fn load_conversation_archive_from_file(
    alloc: Allocator,
    file: std.Io.File,
    length: u64,
    close_open_turn: bool,
    meta: ?*const session_user_meta.Index,
) ![]session.HistoryTurn {
    var source = HistoryFrameSource{ .log_file = file, .log_length = length, .limit = length, .meta = meta };
    return load_conversation_archive_from_source(alloc, &source, close_open_turn);
}

fn load_conversation_archive_from_source(
    alloc: Allocator,
    source: *HistoryFrameSource,
    close_open_turn: bool,
) ![]session.HistoryTurn {
    var turns: std.ArrayList(session.HistoryTurn) = .empty;
    errdefer {
        for (turns.items) |turn| session.freeHistoryTurn(alloc, turn);
        turns.deinit(alloc);
    }
    var builder = ConversationTurnBuilder.init(alloc);
    builder.meta = source.meta;
    defer builder.deinit();
    var raw_turn_count: usize = 0;
    var compaction_count: usize = 0;
    var frame_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(frame_arena);
    source.reset();
    while (true) {
        const frame = source.next(frame_arena.allocator()) catch |err| switch (err) {
            error.TruncatedEventFrame => break,
            else => return err,
        } orelse break;
        const decoded_value = frame.envelope;
        const completed: ?session.HistoryTurn = switch (decoded_value.event) {
            .user => |value| blk: {
                try builder.beginAtFrame(value, decoded_value.timestamp_ms);
                break :blk null;
            },
            .assistant => |value| blk: {
                try builder.appendAssistantAtFrame(value, decoded_value.timestamp_ms);
                break :blk null;
            },
            .tool_call => |value| blk: {
                try builder.appendToolCallAtFrame(value, decoded_value.timestamp_ms);
                break :blk null;
            },
            .tool_result => |value| blk: {
                try builder.appendToolResult(value);
                break :blk null;
            },
            .steering => |value| blk: {
                try builder.appendSteeringAtFrame(value, decoded_value.timestamp_ms);
                break :blk null;
            },
            .cot_review => |value| blk: {
                try builder.appendCotReview(value);
                break :blk null;
            },
            .turn_completed => |value| try builder.finishAssistant(value),
            .interrupted => |value| try builder.finishInterrupted(value),
            .context_checkpoint => |value| blk: {
                if (builder.calls.items.len != 0 or builder.results.items.len != 0) {
                    return error.InvalidConversationFrame;
                }
                try builder.finishStandalone();
                compaction_count += 1;
                break :blk .{ .compacted_summary = .{
                    .summary = try mem_utils.dupe(alloc, value.summary),
                    .frames = try types.dupeImageAttachmentSlice(alloc, value.frames),
                    .snapcompact_archive = if (value.snapcompact_archive) |archive| try types.dupeSnapcompactArchive(alloc, archive) else null,
                    .removed_turn_count = raw_turn_count,
                    .compaction_count = compaction_count,
                    .root_user_messages_complete = false,
                    .permission_feedback_complete = false,
                } };
            },
        };
        if (completed) |turn| {
            errdefer session.freeHistoryTurn(alloc, turn);
            try turns.append(alloc, turn);
            if (turn != .compacted_summary) raw_turn_count += 1;
        }
        _ = frame_arena.reset(.retain_capacity);
    }
    if (close_open_turn and builder.user != null) {
        const completed = try builder.finishInterrupted(.{ .reason = .failed });
        errdefer session.freeHistoryTurn(alloc, completed);
        try turns.append(alloc, completed);
    }
    return turns.toOwnedSlice(alloc);
}

const ConversationReplayWindow = struct {
    offset: u64 = 0,
    prior_turn_count: usize = 0,
    compaction_count: usize = 0,
    last_complete_seq: u64 = 0,
    active_user_offset: ?u64 = null,
    checkpoint_offset: ?u64 = null,
    coverage: u64 = 0,
};

const ConversationReplayScan = struct {
    window: ConversationReplayWindow = .{},
    turn_count: usize = 0,
    last_seq: u64 = 0,
    active_user_offset: ?u64 = null,

    fn observe(self: *ConversationReplayScan, offset: u64, seq: u64, event: session_event.ConversationEvent) !void {
        const expected_seq = std.math.add(u64, self.last_seq, 1) catch return error.InvalidConversationFrame;
        if (seq != expected_seq) return error.InvalidConversationFrame;
        self.last_seq = seq;
        switch (event) {
            .user => {
                if (self.active_user_offset != null) return error.InvalidConversationFrame;
                self.active_user_offset = offset;
            },
            .turn_completed, .interrupted => {
                if (self.active_user_offset == null) return error.InvalidConversationFrame;
                self.active_user_offset = null;
                self.turn_count = std.math.add(usize, self.turn_count, 1) catch return error.InvalidConversationFrame;
                self.window.last_complete_seq = seq;
            },
            .context_checkpoint => |checkpoint| {
                self.window = .{
                    .offset = offset,
                    .prior_turn_count = self.turn_count,
                    .compaction_count = std.math.add(usize, self.window.compaction_count, 1) catch return error.InvalidConversationFrame,
                    .last_complete_seq = seq,
                    .active_user_offset = self.active_user_offset,
                    .checkpoint_offset = offset,
                    .coverage = checkpoint.covers_through_seq,
                };
            },
            else => {},
        }
    }

    fn finish(self: *const ConversationReplayScan, alloc: Allocator, source: *HistoryFrameSource) !ConversationReplayWindow {
        var window = self.window;
        // Coverage can precede the checkpoint: retain the recent exchanges
        // between those boundaries rather than replaying only after the record.
        if (window.checkpoint_offset != null) {
            window.offset = 0;
            window.active_user_offset = null;
            window.prior_turn_count = 0;
            source.reset();
            var frame_arena = std.heap.ArenaAllocator.init(alloc);
            defer mem_utils.deinit_arena(frame_arena);
            while (true) {
                const frame = (try source.next(frame_arena.allocator())) orelse break;
                if (frame.envelope.seq > window.coverage) break;
                switch (frame.envelope.event) {
                    .user => window.active_user_offset = frame.log_offset,
                    .turn_completed, .interrupted => {
                        window.active_user_offset = null;
                        window.prior_turn_count += 1;
                    },
                    else => {},
                }
                window.offset = frame.nextOffset();
                _ = frame_arena.reset(.retain_capacity);
            }
        }
        return window;
    }
};

fn findConversationReplayWindow(
    alloc: Allocator,
    source: *HistoryFrameSource,
) !ConversationReplayWindow {
    var scan: ConversationReplayScan = .{};
    source.reset();
    var frame_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(frame_arena);
    while (true) {
        const frame = source.next(frame_arena.allocator()) catch |err| switch (err) {
            error.TruncatedEventFrame => break,
            else => return err,
        } orelse break;
        try scan.observe(frame.log_offset, frame.envelope.seq, frame.envelope.event);
        _ = frame_arena.reset(.retain_capacity);
    }
    return scan.finish(alloc, source);
}

const ConversationTurnBuilder = struct {
    alloc: Allocator,
    user: ?types.UserTurn = null,
    pending_assistant: ?[]u8 = null,
    pending_assistant_created_at_ms: ?i64 = null,
    pending_step_created_at_ms: ?i64 = null,
    pending_replay: ?types.ProviderReplay = null,
    calls: std.ArrayList(types.ToolCall) = .empty,
    results: std.ArrayList(types.PersistedToolResult) = .empty,
    steps: std.ArrayList(types.ToolExecutionStep) = .empty,
    steering: std.ArrayList(types.PersistedSteering) = .empty,
    cot_reviews: std.ArrayList(types.PersistedCotReview) = .empty,
    /// Borrowed sidecar for user records written in main's strict shape.
    meta: ?*const session_user_meta.Index = null,

    fn init(alloc: Allocator) ConversationTurnBuilder {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *ConversationTurnBuilder) void {
        if (self.user) |user| types.freeUserTurn(self.alloc, user);
        if (self.pending_assistant) |text| mem_utils.free(self.alloc, text);
        if (self.pending_replay) |replay| types.freeProviderReplay(self.alloc, replay);
        for (self.calls.items) |call| types.freeToolCall(self.alloc, call);
        self.calls.deinit(self.alloc);
        for (self.results.items) |result| freeConversationToolResult(self.alloc, result);
        self.results.deinit(self.alloc);
        for (self.steps.items) |step| {
            if (step.assistant) |text| mem_utils.free(self.alloc, text);
            if (step.provider_replay) |replay| types.freeProviderReplay(self.alloc, replay);
            types.freeToolCallSlice(self.alloc, step.tool_calls);
            types.freePersistedToolResults(self.alloc, step.tool_results);
        }
        for (self.steering.items) |item| types.freePersistedSteeringItem(self.alloc, item);
        for (self.cot_reviews.items) |item| types.freeCotReview(self.alloc, item.review);
        self.cot_reviews.deinit(self.alloc);
        self.steps.deinit(self.alloc);
        self.steering.deinit(self.alloc);
        self.* = undefined;
    }

    fn isIdle(self: *const ConversationTurnBuilder) bool {
        return self.user == null and
            self.pending_assistant == null and
            self.calls.items.len == 0 and
            self.results.items.len == 0 and
            self.steps.items.len == 0 and
            self.steering.items.len == 0 and self.cot_reviews.items.len == 0;
    }

    fn begin(
        self: *ConversationTurnBuilder,
        value: session_event.ConversationUser,
    ) !void {
        return self.beginAtFrame(value, null);
    }

    /// `timestamp_ms` is the user record's envelope time, its sidecar key.
    fn beginAtFrame(
        self: *ConversationTurnBuilder,
        value: session_event.ConversationUser,
        timestamp_ms: ?i64,
    ) !void {
        if (!self.isIdle()) return error.InvalidConversationFrame;
        const inline_fields: session_user_meta.Fields = .{ .skills = value.skills, .presentation_id = value.presentation_id, .root_turn_id = value.root_turn_id };
        const fields = if (timestamp_ms) |time| session_user_meta.merge(inline_fields, self.meta, time, value.text) else inline_fields;
        self.user = try types.dupeUserTurn(self.alloc, .{
            .text = @constCast(value.text),
            .images = @constCast(value.images),
            .skills = fields.skills,
            .presentation_id = fields.presentation_id,
            .root_turn_id = fields.root_turn_id,
            .continuation = value.continuation,
            .host_continuation = value.host_continuation,
            .work_id = if (value.work_id) |work_id| @constCast(work_id) else null,
            .runtime_context = if (value.runtime_context) |context| @constCast(context) else null,
            .correction = value.correction,
        });
    }

    fn appendAssistantAtFrame(self: *ConversationTurnBuilder, value: session_event.ConversationAssistant, timestamp_ms: i64) !void {
        var timed = value;
        // Unmarked envelopes carry batch commit time, not event occurrence time.
        timed.created_at_ms = if (value.created_at_ms != null) timestamp_ms else null;
        try self.appendAssistant(timed);
    }

    fn appendAssistant(self: *ConversationTurnBuilder, value: session_event.ConversationAssistant) !void {
        if (self.calls.items.len == 0 and self.results.items.len == 0) try self.finishStandalone();
        if (self.user == null or self.pending_assistant != null or self.calls.items.len != 0) {
            return error.InvalidConversationFrame;
        }
        {
            const text = try mem_utils.dupe(self.alloc, value.text);
            errdefer mem_utils.free(self.alloc, text);
            self.pending_replay = if (value.provider_replay) |replay| try types.dupeProviderReplay(self.alloc, replay) else null;
            self.pending_assistant = text;
            self.pending_assistant_created_at_ms = value.created_at_ms;
        }
        if (value.standalone_response) try self.finishStep();
    }

    fn appendToolCallAtFrame(self: *ConversationTurnBuilder, value: session_event.ConversationToolCall, timestamp_ms: i64) !void {
        var timed = value;
        timed.created_at_ms = if (value.created_at_ms != null) timestamp_ms else null;
        try self.appendToolCall(timed);
    }

    fn appendToolCall(
        self: *ConversationTurnBuilder,
        value: session_event.ConversationToolCall,
    ) !void {
        if (self.user == null or self.results.items.len != 0) {
            return error.InvalidConversationFrame;
        }
        for (self.calls.items) |call| {
            if (std.mem.eql(u8, call.id, value.call_id)) return error.InvalidConversationFrame;
        }
        const call = try types.dupeToolCall(self.alloc, .{
            .id = value.call_id,
            .name = value.tool_name,
            .arguments_json = value.arguments_json,
            .argument_integrity = value.argument_integrity,
            .provisional_id = value.provisional_id,
            .provider_result = value.provider_result,
            .native = value.native,
            .final_identity = value.final_identity,
            .provenance = value.provenance,
            .code_origin = value.code_origin,
        });
        errdefer types.freeToolCall(self.alloc, call);
        if (self.calls.items.len == 0) self.pending_step_created_at_ms = value.created_at_ms;
        try self.calls.append(self.alloc, call);
    }

    fn appendToolResult(
        self: *ConversationTurnBuilder,
        value: session_event.ConversationToolResult,
    ) !void {
        if (self.user == null or self.calls.items.len == 0) {
            return error.InvalidConversationFrame;
        }
        var matching_call = false;
        for (self.calls.items) |call| {
            if (!std.mem.eql(u8, call.id, value.call_id)) continue;
            if (!std.mem.eql(u8, call.name, value.tool_name)) {
                return error.InvalidConversationFrame;
            }
            matching_call = true;
            break;
        }
        if (!matching_call) return error.InvalidConversationFrame;
        for (self.results.items) |result| {
            if (std.mem.eql(u8, result.tool_call_id, value.call_id)) {
                return error.InvalidConversationFrame;
            }
        }

        const result = try dupeConversationToolResult(self.alloc, value);
        errdefer freeConversationToolResult(self.alloc, result);
        try self.results.append(self.alloc, result);
        if (self.results.items.len == self.calls.items.len) try self.finishStep();
    }

    fn finishStandalone(self: *ConversationTurnBuilder) !void {
        if (self.calls.items.len != 0 or self.results.items.len != 0) return error.InvalidConversationFrame;
        const text = self.pending_assistant orelse return;
        if (text.len == 0 and self.pending_replay == null) {
            mem_utils.free(self.alloc, text);
            self.pending_assistant = null;
            self.pending_assistant_created_at_ms = null;
            return;
        }
        try self.finishStep();
    }

    fn finishStep(self: *ConversationTurnBuilder) !void {
        try self.steps.ensureUnusedCapacity(self.alloc, 1);
        const calls = try self.calls.toOwnedSlice(self.alloc);
        errdefer types.freeToolCallSlice(self.alloc, calls);
        const results = try self.results.toOwnedSlice(self.alloc);
        errdefer types.freePersistedToolResults(self.alloc, results);
        // The conversation event format predates nullable assistant text: an
        // empty tool-step text represents absent content, not a JSON string.
        if (self.pending_assistant) |text| {
            if (text.len == 0) {
                mem_utils.free(self.alloc, text);
                self.pending_assistant = null;
            }
        }
        self.steps.appendAssumeCapacity(.{
            .assistant = self.pending_assistant,
            .created_at_ms = self.pending_step_created_at_ms orelse self.pending_assistant_created_at_ms,
            .assistant_created_at_ms = self.pending_assistant_created_at_ms,
            .provider_replay = self.pending_replay,
            .tool_calls = calls,
            .tool_results = results,
        });
        self.pending_assistant = null;
        self.pending_assistant_created_at_ms = null;
        self.pending_step_created_at_ms = null;
        self.pending_replay = null;
    }

    fn appendCotReview(self: *ConversationTurnBuilder, value: session_event.ConversationCotReview) !void {
        if (self.user == null or self.calls.items.len != 0 or self.results.items.len != 0) return error.InvalidConversationFrame;
        const review = try types.dupeCotReview(self.alloc, value.review());
        errdefer types.freeCotReview(self.alloc, review);
        try self.cot_reviews.append(self.alloc, .{ .review = review, .after_tool_step_count = self.steps.items.len, .created_at_ms = value.created_at_ms });
    }

    fn appendSteeringAtFrame(self: *ConversationTurnBuilder, value: session_event.ConversationText, timestamp_ms: i64) !void {
        var timed = value;
        timed.created_at_ms = if (value.created_at_ms != null) timestamp_ms else null;
        try self.appendSteering(timed);
    }

    fn appendSteering(self: *ConversationTurnBuilder, value: session_event.ConversationText) !void {
        if (self.user == null or self.calls.items.len != 0 or self.results.items.len != 0) {
            return error.InvalidConversationFrame;
        }
        if (self.pending_replay != null) try self.finishStep();
        const owned = try mem_utils.dupe(self.alloc, value.text);
        errdefer mem_utils.free(self.alloc, owned);
        const presentation_id = if (value.presentation_id) |id| try mem_utils.dupe(self.alloc, id) else null;
        errdefer if (presentation_id) |id| mem_utils.free(self.alloc, id);
        const reminder: ?types.HostReminderMeta = if (value.host_reminder) |meta|
            .{ .kind = meta.kind, .id = try mem_utils.dupe(self.alloc, meta.id) }
        else
            null;
        errdefer if (reminder) |meta| mem_utils.free(self.alloc, meta.id);
        const notice = if (value.host_reminder_notice) |body| try mem_utils.dupe(self.alloc, body) else null;
        errdefer if (notice) |body| mem_utils.free(self.alloc, body);
        try self.steering.append(self.alloc, .{
            .text = owned,
            .presentation_id = presentation_id,
            .created_at_ms = value.created_at_ms,
            .assistant_prefix = self.pending_assistant,
            .assistant_prefix_created_at_ms = self.pending_assistant_created_at_ms,
            .after_tool_step_count = self.steps.items.len,
            .delivery = value.delivery,
            .root_user_authority = value.root_user_authority,
            .host_reminder = reminder,
            .host_reminder_notice = notice,
        });
        self.pending_assistant = null;
        self.pending_assistant_created_at_ms = null;
    }

    fn finishAssistant(
        self: *ConversationTurnBuilder,
        completed: session_event.ConversationTurnCompleted,
    ) !session.HistoryTurn {
        if (self.user == null or self.calls.items.len != 0 or self.results.items.len != 0) {
            return error.InvalidConversationFrame;
        }
        const assistant = if (self.pending_assistant) |text|
            text
        else
            try mem_utils.dupe(self.alloc, "");
        errdefer if (self.pending_assistant == null) mem_utils.free(self.alloc, assistant);
        const execution = try self.takeExecution(
            completed.files,
            completed.turn_summary,
            completed.checklist,
            completed.conversation_pins,
            completed.provider_error,
        );
        const user = self.user.?;
        const assistant_created_at_ms = self.pending_assistant_created_at_ms;
        self.user = null;
        self.pending_assistant = null;
        self.pending_assistant_created_at_ms = null;
        const replay = self.pending_replay;
        self.pending_replay = null;
        return .{ .assistant = .{
            .user = user,
            .assistant = assistant,
            .assistant_created_at_ms = assistant_created_at_ms,
            .execution = execution,
            .provider_replay = replay,
        } };
    }

    fn finishInterrupted(
        self: *ConversationTurnBuilder,
        value: session_event.ConversationInterruption,
    ) !session.HistoryTurn {
        if (self.user == null or self.results.items.len != 0 or self.calls.items.len > 1) {
            return error.InvalidConversationFrame;
        }
        if (self.calls.items.len == 0) try self.finishStandalone();
        const tool_call = if (self.calls.items.len == 1)
            self.calls.orderedRemove(0)
        else
            null;
        errdefer if (tool_call) |call| types.freeToolCall(self.alloc, call);
        if (self.pending_assistant) |text| {
            mem_utils.free(self.alloc, text);
            self.pending_assistant = null;
        }
        if (self.pending_replay) |replay| {
            telemetry.log(.warn, "session", .{}, "provider replay omitted reason=interrupted_association", .{});
            types.freeProviderReplay(self.alloc, replay);
            self.pending_replay = null;
        }
        self.pending_assistant_created_at_ms = null;
        self.pending_step_created_at_ms = null;
        const assistant = if (value.partial_text) |text|
            try mem_utils.dupe(self.alloc, text)
        else
            null;
        errdefer if (assistant) |text| mem_utils.free(self.alloc, text);
        const replay = if (value.command_replay_ref) |handle| blk: {
            const owned_handle = try mem_utils.dupe(self.alloc, handle);
            break :blk types.CommandOutputReplay{ .available = .{
                .handle = owned_handle,
                .framed_bytes = std.math.cast(
                    usize,
                    value.command_replay_bytes.?,
                ) orelse {
                    mem_utils.free(self.alloc, owned_handle);
                    return error.ConversationSizeOverflow;
                },
            } };
        } else null;
        errdefer if (replay) |owned| types.freeCommandOutputReplay(self.alloc, owned);
        const command_artifact = if (value.command_artifact_ref) |handle|
            try mem_utils.dupe(self.alloc, handle)
        else
            null;
        errdefer if (command_artifact) |handle| mem_utils.free(self.alloc, handle);
        const cancelled_command = if (replay != null or command_artifact != null)
            types.CancelledCommandPresentation{
                .output_replay = replay,
                .command_artifact_handle = command_artifact,
            }
        else
            null;
        const execution = try self.takeExecution(
            value.files,
            value.turn_summary,
            value.checklist,
            value.conversation_pins,
            null,
        );
        const user = self.user.?;
        self.user = null;
        return .{ .interrupted = .{
            .user = user,
            .assistant = assistant,
            .assistant_created_at_ms = value.assistant_created_at_ms,
            .tool_call = tool_call,
            .execution = execution,
            .cancelled_command = cancelled_command,
            .terminal_reason = value.reason,
            .cancellation_origin = value.cancellation_origin,
        } };
    }

    fn takeExecution(
        self: *ConversationTurnBuilder,
        files_source: []const types.FileEvidence,
        turn_summary: ?types.TurnSummary,
        checklist_source: ?types.TurnChecklist,
        pins_source: ?types.ConversationPins,
        provider_error_source: ?@import("../i18n/localized_text.zig").LocalizedText,
    ) !types.ExecutionMemory {
        const steps = try self.steps.toOwnedSlice(self.alloc);
        errdefer types.freeToolExecutionSteps(self.alloc, steps);
        const steering = try self.steering.toOwnedSlice(self.alloc);
        errdefer types.freePersistedSteering(self.alloc, steering);
        const cot_reviews = try self.cot_reviews.toOwnedSlice(self.alloc);
        errdefer types.freePersistedCotReviews(self.alloc, cot_reviews);
        const files = try types.dupeFileEvidenceSlice(self.alloc, files_source);
        errdefer types.freeFileEvidenceSlice(self.alloc, files);
        const checklist = if (checklist_source) |value| try types.dupeTurnChecklist(self.alloc, value) else null;
        errdefer if (checklist) |value| types.freeTurnChecklist(self.alloc, value);
        const provider_error = if (provider_error_source) |message| try message.clone(self.alloc) else null;
        errdefer if (provider_error) |message| message.deinit(self.alloc);
        const pins = if (pins_source) |value| try value.dupe(self.alloc) else null;
        return .{
            .tool_steps = steps,
            .files = files,
            .steering = steering,
            .cot_reviews = cot_reviews,
            .turn_summary = turn_summary,
            .provider_error = provider_error,
            .checklist = checklist,
            .conversation_pins = pins,
        };
    }
};

test "conversation replay keeps reasoning-only assistant units before the final reply" {
    const alloc = std.testing.allocator;
    var builder = ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    const replay = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\"}]" };
    try builder.begin(.{ .text = "question" });
    try builder.appendAssistant(.{ .text = "", .provider_replay = replay });
    try builder.appendAssistant(.{ .text = "answer" });
    const turn = try builder.finishAssistant(.{});
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqualStrings("answer", turn.assistant.assistant);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, turn.assistant.execution.tool_steps[0].provider_replay.?.parts_json);
}

test "conversation replay restores empty tool assistant content as absent" {
    const alloc = std.testing.allocator;
    var builder = ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    try builder.begin(.{ .text = "question" });
    try builder.appendAssistant(.{ .text = "" });
    try builder.appendToolCall(.{ .call_id = "call", .tool_name = "read", .arguments_json = "{}" });
    try builder.appendToolResult(.{
        .call_id = "call",
        .tool_name = "read",
        .status = .success,
        .artifact_ref = "",
        .stored_bytes = 6,
        .completeness = .complete,
        .preview = "result",
    });
    try builder.appendAssistant(.{ .text = "answer" });
    const turn = try builder.finishAssistant(.{});
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.execution.tool_steps.len);
    try std.testing.expect(turn.assistant.execution.tool_steps[0].assistant == null);
}

test "conversation replay retains proven steering on a host report" {
    const alloc = std.testing.allocator;
    var builder = ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    try builder.begin(.{ .text = "host report", .host_continuation = true });
    try builder.appendSteering(.{ .text = "same update", .host_reminder = .{ .kind = .background_turn_result, .id = "same-text" } });
    try builder.appendSteering(.{ .text = "same update", .root_user_authority = true, .presentation_id = "draft-origin-2" });
    try builder.appendAssistant(.{ .text = "Reported." });
    const turn = try builder.finishAssistant(.{});
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(!turn.assistant.execution.steering[0].root_user_authority);
    try std.testing.expect(turn.assistant.execution.steering[1].root_user_authority);
    try std.testing.expect(turn.assistant.execution.steering[0].presentation_id == null);
    try std.testing.expectEqualStrings("draft-origin-2", turn.assistant.execution.steering[1].presentation_id.?);
}

test "reasoning-only checkpoint coverage and replay count the same completed unit" {
    const alloc = std.testing.allocator;
    const replay = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\"}]" };
    const events = [_]session_event.ConversationEvent{
        .{ .user = .{ .text = "question" } },
        .{ .assistant = .{ .text = "", .provider_replay = replay } },
        .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "prior facts" } },
    };
    var progress: ConversationProgress = .{};
    var builder = ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    for (events, 1..) |event, seq| {
        try progress.observe(@intCast(seq), event, .{ .tool_steps = 1 });
        switch (event) {
            .user => |value| try builder.begin(value),
            .assistant => |value| try builder.appendAssistant(value),
            .context_checkpoint => try builder.finishStep(),
            else => unreachable,
        }
    }
    try std.testing.expectEqual(@as(u64, 2), progress.coverage);
    try std.testing.expectEqual(@as(usize, 1), progress.point.tool_steps);
    try std.testing.expectEqual(progress.point.tool_steps, builder.steps.items.len);
    try builder.appendAssistant(.{ .text = "final", .provider_replay = replay });
    try progress.observe(4, .{ .assistant = .{ .text = "final", .provider_replay = replay } }, null);
    try progress.observe(5, .{ .turn_completed = .{} }, null);
    const turn = try builder.finishAssistant(.{});
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqual(@as(usize, 1), progress.point.turns);
    try std.testing.expectEqual(@as(usize, 1), turn.assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, turn.assistant.provider_replay.?.parts_json);
}

test "reasoning-only history keeps an empty final response as a distinct boundary" {
    const alloc = std.testing.allocator;
    const replay = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\"}]" };
    var steps = [_]types.ToolExecutionStep{.{ .provider_replay = replay }};
    var events: std.ArrayList(session_event.ConversationEvent) = .empty;
    defer events.deinit(alloc);
    try session_event.appendHistoryTurnConversationEvents(alloc, &events, .{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } });
    var builder = ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    var progress: ConversationProgress = .{};
    for (events.items, 1..) |event, seq| {
        try progress.observe(@intCast(seq), event, .{ .tool_steps = 1 });
        switch (event) {
            .user => |value| try builder.begin(value),
            .assistant => |value| try builder.appendAssistant(value),
            .turn_completed => |value| {
                const turn = try builder.finishAssistant(value);
                defer types.freeHistoryTurn(alloc, turn);
                try std.testing.expectEqual(@as(usize, 1), turn.assistant.execution.tool_steps.len);
                try std.testing.expectEqualStrings("", turn.assistant.assistant);
                try std.testing.expect(turn.assistant.provider_replay == null);
            },
            else => unreachable,
        }
    }
    try std.testing.expectEqual(@as(u64, 2), progress.coverage);
}

fn dupeConversationToolResult(
    alloc: Allocator,
    value: session_event.ConversationToolResult,
) !types.PersistedToolResult {
    const call_id = try mem_utils.dupe(alloc, value.call_id);
    errdefer mem_utils.free(alloc, call_id);
    const tool_name = try mem_utils.dupe(alloc, value.tool_name);
    errdefer mem_utils.free(alloc, tool_name);
    const output = try mem_utils.dupe(alloc, value.preview orelse "");
    errdefer mem_utils.free(alloc, output);
    const handle = try mem_utils.dupe(alloc, value.artifact_ref);
    errdefer mem_utils.free(alloc, handle);
    const image_handle = if (value.tool_image_handle) |image_ref| try mem_utils.dupe(alloc, image_ref) else null;
    errdefer if (image_handle) |image_ref| mem_utils.free(alloc, image_ref);
    const preview = if (value.preview) |text| try mem_utils.dupe(alloc, text) else null;
    errdefer if (preview) |text| mem_utils.free(alloc, text);
    var permission_feedback: [][]u8 = if (value.permission_feedback.len > 0)
        try alloc.alloc([]u8, value.permission_feedback.len)
    else
        &.{};
    errdefer if (permission_feedback.len > 0) mem_utils.free(alloc, permission_feedback);
    var feedback_count: usize = 0;
    errdefer for (permission_feedback[0..feedback_count]) |feedback| {
        mem_utils.free(alloc, feedback);
    };
    for (value.permission_feedback, 0..) |feedback, index| {
        permission_feedback[index] = try mem_utils.dupe(alloc, feedback);
        feedback_count += 1;
    }
    const command_output_replay: ?types.CommandOutputReplay = if (value.command_replay_ref) |replay_ref| blk: {
        const replay_handle = try mem_utils.dupe(alloc, replay_ref);
        break :blk .{ .available = .{
            .handle = replay_handle,
            .framed_bytes = std.math.cast(
                usize,
                value.command_replay_bytes.?,
            ) orelse {
                mem_utils.free(alloc, replay_handle);
                return error.ConversationSizeOverflow;
            },
        } };
    } else null;
    errdefer if (command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    };
    const committed_file_presentation = if (value.committed_file_presentation) |presentation|
        try types.dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    };
    const stored_bytes = std.math.cast(usize, value.stored_bytes) orelse
        return error.ConversationSizeOverflow;
    const output_bytes = std.math.cast(
        usize,
        value.output_bytes orelse value.stored_bytes,
    ) orelse return error.ConversationSizeOverflow;
    const native = if (value.native) |metadata| try types.dupeNativeToolResult(alloc, metadata) else null;
    return .{
        .tool_call_id = call_id,
        .tool_name = tool_name,
        .status = value.status,
        .output = output,
        .output_handle = handle,
        .tool_image_handle = image_handle,
        .preview = preview,
        .output_bytes = output_bytes,
        .stored_output_bytes = stored_bytes,
        .truncated = value.completeness != .complete,
        .provider_native = value.provider_native,
        .native = native,
        .review_feedback = value.review_feedback,
        .created_at_ms = value.created_at_ms,
        .permission_feedback = permission_feedback,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = value.command_process_presentation,
        .terminal_action_presentation = value.terminal_action_presentation,
    };
}

fn freeConversationToolResult(
    alloc: Allocator,
    result: types.PersistedToolResult,
) void {
    mem_utils.free(alloc, result.tool_call_id);
    mem_utils.free(alloc, result.tool_name);
    mem_utils.free(alloc, result.output);
    if (result.output_handle) |handle| mem_utils.free(alloc, handle);
    types.freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| mem_utils.free(alloc, handle);
    if (result.preview) |preview| mem_utils.free(alloc, preview);
    for (result.permission_feedback) |feedback| mem_utils.free(alloc, feedback);
    if (result.permission_feedback.len > 0) mem_utils.free(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    }
    if (result.native) |native| types.freeNativeToolResult(alloc, native);
}

fn latestConversationCheckpointIndex(history: []const session.HistoryTurn) usize {
    var index: usize = 0;
    for (history, 0..) |turn, candidate| {
        if (turn == .compacted_summary) index = candidate;
    }
    return index;
}

fn restoreContextResultBodies(alloc: Allocator, dir: *io_mod.VerifiedDir, history: []session.HistoryTurn) !void {
    var capability: ?session_child_store.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    for (history) |*turn| {
        const execution = switch (turn.*) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => continue,
        };
        try restoreExecutionResultBodies(alloc, dir, &capability, execution);
    }
}

fn restoreExecutionResultBodies(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    capability: *?session_child_store.SessionChildCapability,
    execution: *types.ExecutionMemory,
) !void {
    for (execution.tool_steps) |*step| for (step.tool_results) |*result| {
        const handle = result.output_handle orelse continue;
        if (!result.truncated and result.output.len == result.stored_output_bytes) continue;
        const body = if (result.truncated)
            try result_store.formatStoredResultOutput(alloc, handle, result.preview orelse "", result.stored_output_bytes)
        else blk: {
            if (capability.* == null) {
                const path = try io_mod.dirRealpathAlloc(alloc, dir.dir, ".");
                defer mem_utils.free(alloc, path);
                capability.* = try session_child_store.SessionChildCapability.init(alloc, dir.dir, path, .read_only);
            }
            break :blk result_store.readForReplayManaged(alloc, &capability.*.?, handle, result.stored_output_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    telemetry.event(.warn, "session", "context_result_unavailable", .{}, "handle_bytes={d} err={s}; marking content unavailable", .{ handle.len, @errorName(err) });
                    const unavailable = try mem_utils.dupe(alloc, "Saved tool-result content is unavailable. The complete output could not be restored.");
                    result.truncated = true;
                    break :blk unavailable;
                },
            };
        };
        mem_utils.free(alloc, result.output);
        result.output = body;
    };
}

fn projectConversationImageLocators(
    alloc: Allocator,
    images: []types.ImageAttachment,
) !void {
    for (images) |*image| {
        const snapshot_path = image.snapshot_path orelse continue;
        if (!std.fs.path.isAbsolute(snapshot_path)) continue;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const projected = try session.projectSnapshotLocator(
            &buffer,
            snapshot_path,
        );
        const owned = try mem_utils.dupe(alloc, projected);
        mem_utils.free(alloc, snapshot_path);
        image.snapshot_path = owned;
    }
}

/// Writes each snapcompact frame that still carries inline bytes once into the
/// session `images/` directory under the canonical digest-named leaf, and
/// returns owned copies holding only the session-relative locator and digest.
/// Frames already backed by a snapshot are only projected to their locator.
fn persistCheckpointFrames(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    frames: []const types.ImageAttachment,
) ![]types.ImageAttachment {
    if (frames.len == 0) return &.{};
    var images_dir: ?io_mod.VerifiedDir = null;
    defer if (images_dir) |*value| value.close();
    const out = try alloc.alloc(types.ImageAttachment, frames.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |frame| types.freeImageAttachment(alloc, frame);
        mem_utils.free(alloc, out);
    }
    for (frames) |frame| {
        const digest = frame.snapshot_sha256 orelse return error.MissingImageSnapshot;
        if (digest.len != 64) return error.InvalidImageSnapshotDigest;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const locator = if (frame.inline_data) |bytes| blk: {
            const leaf = try std.fmt.bufPrint(&buffer, "image-{d}-{s}.bin", .{ frame.id, digest[0..16] });
            if (images_dir == null) images_dir = try io_mod.openOrCreateVerifiedPrivateDir(dir, "images");
            try io_mod.durableReplaceVerified(alloc, &images_dir.?, leaf, bytes);
            break :blk try mem_utils.dupe(alloc, try std.fmt.bufPrint(buffer[leaf.len..], "images/{s}", .{leaf}));
        } else blk: {
            const path = frame.snapshot_path orelse return error.MissingImageSnapshot;
            break :blk try mem_utils.dupe(alloc, try session.projectSnapshotLocator(&buffer, path));
        };
        errdefer mem_utils.free(alloc, locator);
        const path = try std.fmt.allocPrint(alloc, "snapcompact://frame-{d}", .{frame.id});
        errdefer mem_utils.free(alloc, path);
        const media_type = try mem_utils.dupe(alloc, frame.media_type);
        errdefer mem_utils.free(alloc, media_type);
        out[built] = .{
            .id = frame.id,
            .path = path,
            .media_type = media_type,
            .snapshot_path = locator,
            .snapshot_sha256 = try mem_utils.dupe(alloc, digest),
        };
        built += 1;
    }
    return out;
}

/// Owned copies of already-persisted frames with absolute snapshot paths
/// projected to session-relative locators. Inline-only frames cannot be
/// referenced from the event log and fail validation at append time.
fn projectCheckpointFrameLocators(
    alloc: Allocator,
    frames: []const types.ImageAttachment,
) ![]types.ImageAttachment {
    const copy = try types.dupeImageAttachmentSlice(alloc, frames);
    errdefer types.freeImageAttachmentSlice(alloc, copy);
    try projectConversationImageLocators(alloc, copy);
    return copy;
}

fn externalizeConversationTurnResults(
    alloc: Allocator,
    turn: *session.HistoryTurn,
    capability: ?*session_child_store.SessionChildCapability,
) !void {
    const execution = switch (turn.*) {
        .assistant => |*entry| &entry.execution,
        .interrupted => |*entry| &entry.execution,
        .compacted_summary => return,
    };
    var has_results = false;
    for (execution.tool_steps) |step| {
        if (step.tool_results.len != 0) {
            has_results = true;
            break;
        }
    }
    if (!has_results) return;
    try externalizeExecutionResults(alloc, execution, capability);
}

fn externalizeExecutionResults(
    alloc: Allocator,
    execution: *types.ExecutionMemory,
    capability: ?*session_child_store.SessionChildCapability,
) !void {
    for (execution.tool_steps) |*step| {
        for (step.tool_results) |*result| {
            if (result.tool_images.len > 0 and result.tool_image_handle == null) {
                result.tool_image_handle = try result_store.storeToolImages(
                    alloc,
                    capability orelse return error.SessionChildCapabilityUnavailable,
                    result.tool_call_id,
                    result.tool_name,
                    result.tool_images,
                );
            }
            if (result.output_handle == null) {
                result.output_handle = try result_store.storeLargeResultManaged(
                    alloc,
                    capability orelse return error.SessionChildCapabilityUnavailable,
                    result.tool_call_id,
                    result.tool_name,
                    result.output,
                );
                result.stored_output_bytes = result.output.len;
            }
            if (result.preview == null) {
                result.preview = try result_store.previewText(
                    alloc,
                    result.output,
                    result_store.preview_bytes,
                );
            }
        }
    }
}

pub const Boundary = enum {
    latest_barrier_completed,
};

pub const LockKind = enum {
    session,
};

pub const TestControls = struct {
    context: ?*anyopaque = null,
    boundary_fn: ?*const fn (?*anyopaque, Boundary) anyerror!void = null,
    lock_fn: ?*const fn (?*anyopaque, LockKind) void = null,

    pub fn boundary(self: TestControls, point: Boundary) !void {
        if (self.boundary_fn) |callback| try callback(self.context, point);
    }

    fn lock(self: TestControls, kind: LockKind) void {
        if (self.lock_fn) |callback| callback(self.context, kind);
    }
};

pub const Options = struct {
    test_controls: TestControls = .{},
    session_lock_deadline_ms: u64 = lock_deadline_ms,
};

pub const SessionUpdate = union(enum) {
    preferences_changed: session_event.PreferencesChanged,
    workspace_rebound: session_event.WorkspaceRebound,
    history_turn_committed: session_event.HistoryTurnCommitted,
    usage_checkpointed: session_event.UsageCheckpointed,
    recovery_checkpoint_set: session_event.RecoveryCheckpointSet,
    recovery_checkpoint_cleared: session_event.RecoveryCheckpointCleared,
};

pub const OpenMode = enum {
    read_only,
    writable,
};

pub const CommitPosition = session_replay.CommitPosition;

pub const CleanupReport = struct {
    removed: usize = 0,
    report_only: usize = 0,
    ignored: usize = 0,
};

pub const WritableSessionDir = struct {
    dir: io_mod.VerifiedDir,
    writer_lock: ?io_mod.TimedAdvisoryLock,
    session_id: []u8,
    /// True when a leftover owner marker was present at open time: the
    /// previous owning process exited without deinit (crash or kill). A
    /// still-live parked owner produces the same signal, so callers must
    /// treat it as a reason to be careful, never as proof of corruption.
    previous_owner_died: bool = false,

    pub fn deinit(self: *WritableSessionDir, alloc: Allocator) void {
        self.clearOwnerLiveness();
        if (self.writer_lock) |*lock| lock.release();
        self.dir.close();
        mem_utils.free(alloc, self.session_id);
        self.* = undefined;
    }

    /// Records this process as the live owner of the session directory. The
    /// marker is written on every writable open and removed by deinit while
    /// the writer lock is still held, so a leftover marker means the previous
    /// owner died. Advisory only: probe and write failures degrade to no
    /// signal rather than blocking the open.
    pub fn trackOwnerLiveness(self: *WritableSessionDir, alloc: Allocator) void {
        self.previous_owner_died = entryExists(&self.dir, owner_live_file) catch |err| blk: {
            telemetry.log(.err, "session", .{}, "owner liveness probe failed id={s} err={s}", .{ self.session_id, @errorName(err) });
            break :blk false;
        };
        const body = std.fmt.allocPrint(alloc, "{{\"pid\":{d},\"opened_at_ms\":{d}}}\n", .{
            if (comptime builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else std.c.getpid(),
            io_mod.milliTimestamp(),
        }) catch |err| {
            telemetry.log(.err, "session", .{}, "owner liveness mark allocation failed id={s} err={s}", .{ self.session_id, @errorName(err) });
            return;
        };
        defer mem_utils.free(alloc, body);
        io_mod.durableReplaceVerified(alloc, &self.dir, owner_live_file, body) catch |err| {
            telemetry.log(.err, "session", .{}, "owner liveness mark failed id={s} err={s}", .{ self.session_id, @errorName(err) });
        };
    }

    fn clearOwnerLiveness(self: *WritableSessionDir) void {
        self.dir.dir.deleteFile(io_mod.getIo(), owner_live_file) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                telemetry.log(.err, "session", .{}, "owner liveness clear failed id={s} err={s}", .{ self.session_id, @errorName(err) });
                return;
            },
        };
        io_mod.syncVerifiedDir(self.dir.dir) catch |err| {
            telemetry.log(.err, "session", .{}, "owner liveness clear sync failed id={s} err={s}", .{ self.session_id, @errorName(err) });
        };
    }

    fn isParked(self: *const WritableSessionDir) bool {
        return self.writer_lock == null;
    }

    /// Release `session.lock`. The loaded session must be retired before
    /// acquiring another writer, since its state may no longer match storage.
    pub fn park(self: *WritableSessionDir) void {
        const lock = &(self.writer_lock orelse return);
        lock.release();
        self.writer_lock = null;
    }

    fn entryExistsForTest(self: *WritableSessionDir, name: []const u8) !bool {
        return entryExists(&self.dir, name);
    }
};

/// Owns the unpublished projection, hydrated state and editor payload. The
/// owning writer must outlive this object and keep its write lock throughout.
pub const PreparedTreeNavigation = struct {
    owner: *LoadedWritableSession,
    owns_preparation: bool = true,
    publication: session_tree.Publication,
    writer: ?ConversationWriter,
    state: ?session_codec.DurableSessionState,
    navigation: ?session_tree.Navigation,

    pub fn deinit(self: *PreparedTreeNavigation, alloc: Allocator) void {
        if (self.writer) |*writer| writer.deinit();
        if (self.state) |*state| state.deinit(alloc);
        if (self.navigation) |*navigation| navigation.deinit(alloc);
        self.publication.deinit();
        if (self.owns_preparation) self.owner.tree_preparation_active = false;
        self.* = undefined;
    }
};

fn prepareTreeWriter(alloc: Allocator, publication: *session_tree.Publication) !ConversationWriter {
    var file = try publication.open_events();
    const length = file.length(io_mod.getIo()) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    var source = HistoryFrameSource{ .log_file = file, .log_length = length, .immutable_log = true };
    defer source.deinit(alloc);
    var writer = ConversationWriter.initWithReplayScan(alloc, file, null, &source, null) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    writer.tree_dir = publication.dir;
    writer.meta_dir = publication.dir;
    writer.tree_revision = publication.next_revision;
    return writer;
}

pub const LoadedWritableSession = struct {
    pub const ExternalPromptOrigin = enum {
        root,
        persistent_child,
    };

    active_id: []u8,
    state: session_codec.DurableSessionState,
    /// When non-null, owns all allocations reachable from `state.recovery_checkpoint`
    /// so repeated checkpoint updates coalesce into slabs that munmap on swap.
    recovery_checkpoint_arena: ?std.heap.ArenaAllocator = null,
    conversation_writer: ConversationWriter,
    log: WritableSessionDir,
    test_recovery_replace_ops: if (builtin.is_test) io_mod.DurableOps else void = if (builtin.is_test) .{} else {},
    freshly_started: bool = false,
    /// One unpublished generation may be prepared by this writer at a time.
    tree_preparation_active: bool = false,
    /// Runtime-only latch set when an open turn without a recovery checkpoint
    /// outlived the fresh-prompt boundary wait: some stop paths never commit
    /// the close in-process, so later sends fail fast instead of re-waiting.
    boundary_wedged: bool = false,
    child_capability: ?*session_child_store.SessionChildCapability = null,
    position: CommitPosition,
    /// Runtime-only provenance installed by subagent resume admission. These
    /// fields are never written into the session event log.
    external_prompt_origin: ExternalPromptOrigin = .root,
    external_root_user_messages: [][]u8 = &.{},
    external_root_user_evidence_complete: bool = false,

    /// Tree operations require the host to settle the active worker first.
    pub fn requireTreeBoundary(self: *const LoadedWritableSession) !void {
        try self.requireWritable();
        if (self.conversation_writer.turn_open or self.conversation_writer.pendingToolCallCount() != 0 or self.state.recovery_checkpoint != null) return error.SessionTreeBusy;
        if (self.state.subagent_child) return error.SessionTreeChildSession;
    }

    /// Parent-owned context operations deliberately do not relax the ordinary
    /// tree/fork guard. Store verifies immutable parent ownership separately.
    pub fn requireOwnedChildBoundary(self: *const LoadedWritableSession) !void {
        try self.requireWritable();
        if (!self.state.subagent_child) return error.SessionTreeChildSession;
        if (self.conversation_writer.turn_open or self.conversation_writer.pendingToolCallCount() != 0 or self.state.recovery_checkpoint != null) return error.SessionTreeBusy;
    }

    pub fn setTreeLabel(self: *LoadedWritableSession, alloc: Allocator, target: session_tree.NodeId, label: ?[]const u8) !void {
        try self.requireTreeBoundary();
        var tree = try session_tree.Tree.load(alloc, &self.log.dir);
        defer tree.deinit();
        try tree.set_label(target, label);
        try self.publishTree(alloc, &tree);
    }

    pub fn associateTreeCheckpoint(self: *LoadedWritableSession, alloc: Allocator, target: session_tree.NodeId, checkpoint: []const u8) !void {
        try self.requireTreeBoundary();
        var tree = try session_tree.Tree.load(alloc, &self.log.dir);
        defer tree.deinit();
        try tree.associate_checkpoint(target, checkpoint);
        try self.publishTree(alloc, &tree);
    }

    pub fn associateTreeBeforeCheckpoint(self: *LoadedWritableSession, alloc: Allocator, target: session_tree.NodeId, checkpoint: []const u8) !void {
        try self.requireTreeBoundary();
        var tree = try session_tree.Tree.load(alloc, &self.log.dir);
        defer tree.deinit();
        try tree.associate_before_checkpoint(target, checkpoint);
        try self.publishTree(alloc, &tree);
    }

    /// Prepares selected context without publishing or mutating live state.
    /// The store resolves image locators in this owned value before commit.
    pub fn prepareTreeNavigation(self: *LoadedWritableSession, alloc: Allocator, target: session_tree.NodeId) !PreparedTreeNavigation {
        try self.requireTreeBoundary();
        self.tree_preparation_active = true;
        errdefer self.tree_preparation_active = false;
        var tree = try session_tree.Tree.load(alloc, &self.log.dir);
        defer tree.deinit();
        var user_meta = try session_user_meta.Index.load(alloc, &self.log.dir);
        defer user_meta.deinit();
        tree.user_meta = &user_meta;
        var navigation = try tree.select(alloc, target);
        errdefer navigation.deinit(alloc);
        var publication = try tree.prepare(alloc, &self.log.dir);
        errdefer publication.deinit();
        var writer = try prepareTreeWriter(alloc, &publication);
        errdefer writer.deinit();
        var state = try self.state.dupe(alloc);
        errdefer state.deinit(alloc);
        session.freeHistoryTurnSlice(alloc, state.history);
        state.history = &.{};
        var meta = try session_user_meta.Index.load(alloc, &self.log.dir);
        defer meta.deinit();
        var source = HistoryFrameSource{ .log_file = writer.file, .log_length = writer.committed_bytes, .immutable_log = true, .meta = &meta };
        defer source.deinit(alloc);
        var seq: u64 = 0;
        var open_work_id: ?[]u8 = null;
        defer if (open_work_id) |id| mem_utils.free(alloc, id);
        state.history = try replayConversationHistory(alloc, &source, &seq, &open_work_id, null);
        try restoreContextResultBodies(alloc, &self.log.dir, state.history);
        state.context_history_start = latestConversationCheckpointIndex(state.history);
        const work_id = if (latestConversationWorkId(state.history)) |id| try mem_utils.dupe(alloc, id) else null;
        if (state.last_subagent_work_id) |id| mem_utils.free(alloc, id);
        state.last_subagent_work_id = work_id;
        return .{ .owner = self, .publication = publication, .writer = writer, .state = state, .navigation = navigation };
    }

    /// Consumes prepared fields only on success. After publication, installing
    /// the already-resolved writer/state/editor is infallible and allocation-free.
    pub fn commitTreeNavigation(self: *LoadedWritableSession, alloc: Allocator, prepared: *PreparedTreeNavigation) !session_tree.Navigation {
        try self.requireWriterHealthy();
        if (prepared.owner != self or !prepared.owns_preparation or !self.tree_preparation_active) return error.InvalidSessionTree;
        if (self.conversation_writer.turn_open or self.conversation_writer.pendingToolCallCount() != 0 or self.state.recovery_checkpoint != null) return error.SessionTreeBusy;
        if (prepared.writer == null or prepared.state == null or prepared.navigation == null or
            !std.mem.eql(u8, prepared.state.?.id, self.active_id)) return error.InvalidSessionTree;
        if (((try session_tree.revision(&self.log.dir)) orelse 0) != prepared.publication.base_revision) return error.SessionTreeRevisionConflict;
        // Historical selection must not reactivate an ignored stale sidecar.
        writeConversationRecoveryState(alloc, &self.log.dir, null, self.conversation_writer.last_seq, .{}) catch |err| return self.recordWriteFailure(err);
        prepared.publication.commit(alloc) catch |err| return self.recordWriteFailure(err);
        self.installTreeWriter(prepared.writer.?);
        prepared.writer = null;
        self.clearRecoveryCheckpoint(alloc);
        self.state.deinit(alloc);
        self.state = prepared.state.?;
        prepared.state = null;
        const navigation = prepared.navigation.?;
        prepared.navigation = null;
        prepared.owns_preparation = false;
        self.tree_preparation_active = false;
        return navigation;
    }

    fn publishTree(self: *LoadedWritableSession, alloc: Allocator, tree: *session_tree.Tree) !void {
        var publication = try tree.prepare(alloc, &self.log.dir);
        defer publication.deinit();
        var writer = try prepareTreeWriter(alloc, &publication);
        errdefer writer.deinit();
        publication.commit(alloc) catch |err| return self.recordWriteFailure(err);
        tree.doc.revision = publication.next_revision;
        self.installTreeWriter(writer);
    }

    fn installTreeWriter(self: *LoadedWritableSession, writer: ConversationWriter) void {
        self.conversation_writer.deinit();
        self.conversation_writer = writer;
        self.conversation_writer.refreshDiscoveryProjection(writer.alloc);
        self.position.through_seq = writer.last_seq;
        self.position.through_event_log_bytes = writer.committed_bytes;
        history_snapshot.deleteForRebuild(&self.log.dir);
    }

    /// Only the background handoff transaction may call this with a live turn.
    /// Its durable prepare decision and reader-safe head are already published.
    /// The session's advisory lock and session-wide grants remain untouched.
    pub fn installBackgroundBase(self: *LoadedWritableSession, alloc: Allocator, history: []const types.HistoryTurn, projection_changed: bool) !void {
        const copied = try session.dupeHistoryTurnSlice(alloc, history);
        errdefer session.freeHistoryTurnSlice(alloc, copied);
        if (projection_changed) {
            const file = try session_tree.open_events(&self.log.dir, .read_write);
            const length = file.length(io_mod.getIo()) catch |err| {
                file.close(io_mod.getIo());
                return err;
            };
            var source = HistoryFrameSource{ .log_file = file, .log_length = length, .immutable_log = true };
            defer source.deinit(alloc);
            var writer = ConversationWriter.initWithReplayScan(alloc, file, null, &source, null) catch |err| {
                file.close(io_mod.getIo());
                return err;
            };
            errdefer writer.deinit();
            writer.tree_dir = self.log.dir;
            writer.meta_dir = self.log.dir;
            writer.tree_revision = (try session_tree.revision(&self.log.dir)) orelse 0;
            self.installTreeWriter(writer);
        }
        session.freeHistoryTurnSlice(alloc, self.state.history);
        self.state.history = copied;
        self.state.context_history_start = latestConversationCheckpointIndex(copied);
        self.clearRecoveryCheckpoint(alloc);
        self.boundary_wedged = false;
    }

    pub fn requireWritable(self: *const LoadedWritableSession) !void {
        try self.requireWriterHealthy();
        if (self.tree_preparation_active) return error.SessionTreeBusy;
    }

    fn requireWriterHealthy(self: *const LoadedWritableSession) !void {
        if (self.log.isParked()) return error.SessionWriterParked;
        if (self.conversation_writer.failure) |err| return err;
    }

    fn recordWriteFailure(self: *LoadedWritableSession, err: anyerror) anyerror {
        if (err == error.DurableReplacePostRenameFailed) {
            self.conversation_writer.failure = error.SessionPersistenceUncertain;
            return error.SessionPersistenceUncertain;
        }
        return err;
    }

    pub fn deinit(self: *LoadedWritableSession, alloc: Allocator) void {
        self.conversation_writer.deinit();
        if (self.child_capability) |capability| {
            capability.deinit();
            alloc.destroy(capability);
        }
        for (self.external_root_user_messages) |message| mem_utils.free(alloc, message);
        if (self.external_root_user_messages.len > 0) {
            mem_utils.free(alloc, self.external_root_user_messages);
        }
        mem_utils.free(alloc, self.active_id);
        self.clearRecoveryCheckpoint(alloc);
        self.state.deinit(alloc);
        self.log.deinit(alloc);
        self.* = undefined;
    }

    fn clearRecoveryCheckpoint(self: *LoadedWritableSession, alloc: Allocator) void {
        if (self.recovery_checkpoint_arena) |*arena| {
            self.state.recovery_checkpoint = null;
            arena.deinit();
            self.recovery_checkpoint_arena = null;
        } else if (self.state.recovery_checkpoint) |*prior| {
            prior.deinit(alloc);
            self.state.recovery_checkpoint = null;
        }
    }

    /// Returns a borrowed address that remains stable until deinit.
    pub fn childCapability(
        self: *LoadedWritableSession,
    ) !*session_child_store.SessionChildCapability {
        return if (self.child_capability) |capability|
            capability
        else
            error.SessionChildCapabilityUnavailable;
    }

    /// Releases the one-time resume projection after the owning runtime has
    /// restored it. New conversation events continue through `ConversationWriter`.
    pub fn releaseHydrationHistory(
        self: *LoadedWritableSession,
        alloc: Allocator,
    ) void {
        session.freeHistoryTurnSlice(alloc, self.state.history);
        self.state.history = &.{};
        self.state.context_history_start = 0;
    }

    pub fn prepareHistoryTurnForCommit(
        self: *LoadedWritableSession,
        alloc: Allocator,
        turn: *session.HistoryTurn,
    ) !void {
        try self.requireWritable();
        try externalizeConversationTurnResults(
            alloc,
            turn,
            self.child_capability,
        );
    }

    pub fn renameConversation(
        self: *LoadedWritableSession,
        alloc: Allocator,
        title: []const u8,
    ) !bool {
        try self.requireWritable();
        const bytes = try readManagedFileAlloc(
            alloc,
            &self.log.dir,
            manifest_file,
            session_codec.max_session_metadata_bytes,
        );
        defer mem_utils.free(alloc, bytes);
        var metadata = try session_codec.decodeSessionMetadata(alloc, bytes);
        defer metadata.deinit();
        const encoded = try session_codec.encodeSessionMetadata(alloc, .{
            .id = metadata.value.id,
            .origin_workspace_root = metadata.value.origin_workspace_root,
            .workspace_root = metadata.value.workspace_root,
            .created_at_ms = metadata.value.created_at_ms,
            .updated_at_ms = metadata.value.updated_at_ms,
            .conversation_language = metadata.value.conversation_language,
            .provider = metadata.value.provider,
            .model = metadata.value.model,
            .effort = metadata.value.effort,
            .fast_mode = metadata.value.fast_mode,
            .title = title,
            .subagent_child = metadata.value.subagent_child,
            .conversation_tree = metadata.value.conversation_tree,
        });
        defer mem_utils.free(alloc, encoded);
        io_mod.durableReplaceVerified(
            alloc,
            &self.log.dir,
            manifest_file,
            encoded,
        ) catch |err| return self.recordWriteFailure(err);
        return true;
    }

    pub fn conversationTitle(
        self: *LoadedWritableSession,
        alloc: Allocator,
    ) !?[]u8 {
        const bytes = try readManagedFileAlloc(
            alloc,
            &self.log.dir,
            manifest_file,
            session_codec.max_session_metadata_bytes,
        );
        defer mem_utils.free(alloc, bytes);
        var metadata = try session_codec.decodeSessionMetadata(alloc, bytes);
        defer metadata.deinit();
        return if (metadata.value.title) |title|
            try mem_utils.dupe(alloc, title)
        else
            null;
    }

    pub fn appendEvent(
        self: *LoadedWritableSession,
        alloc: Allocator,
        event: SessionUpdate,
        timestamp_ms: i64,
    ) !CommitPosition {
        try self.requireWritable();
        const result = switch (event) {
            .history_turn_committed => self.appendConversationHistoryEvent(
                alloc,
                event,
                timestamp_ms,
            ),
            .preferences_changed, .workspace_rebound => self.appendConversationMetadataEvent(
                alloc,
                event,
                timestamp_ms,
            ),
            .usage_checkpointed => self.appendConversationUsageEvent(
                alloc,
                event,
                timestamp_ms,
            ),
            .recovery_checkpoint_set, .recovery_checkpoint_cleared => self.appendConversationRecoveryEvent(
                alloc,
                event,
                timestamp_ms,
            ),
        };
        return result catch |err| self.recordWriteFailure(err);
    }

    pub fn commitContextCompaction(
        self: *LoadedWritableSession,
        alloc: Allocator,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
        timestamp_ms: i64,
    ) !CommitPosition {
        try self.requireWritable();
        var prepared: ?session.HistoryTurn = if (active_prefix) |prefix|
            try session.dupeHistoryTurn(alloc, .{ .assistant = prefix })
        else
            null;
        defer if (prepared) |turn| session.freeHistoryTurn(alloc, turn);
        if (prepared) |*turn| try self.prepareHistoryTurnForCommit(alloc, turn);
        var spill_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(spill_arena);
        const append_prefix: ?types.AssistantHistoryTurn = if (prepared) |turn| blk: {
            const projected = try spillHistoryTurnFilePresentations(
                spill_arena.allocator(),
                &self.log.dir,
                turn,
            );
            break :blk projected.assistant;
        } else null;
        const frames = try persistCheckpointFrames(alloc, &self.log.dir, summary.frames);
        defer types.freeImageAttachmentSlice(alloc, frames);
        var persisted = summary;
        persisted.frames = frames;
        try self.conversation_writer.appendContextCompaction(
            alloc,
            timestamp_ms,
            persisted,
            append_prefix,
            retained_from,
        );
        if (prepared) |turn| self.writeFirstConversationTitle(alloc, turn);
        if (self.conversation_writer.failure) |err| return err;
        return self.finishConversationCommit(alloc, timestamp_ms);
    }

    fn appendConversationHistoryEvent(
        self: *LoadedWritableSession,
        alloc: Allocator,
        event: SessionUpdate,
        timestamp_ms: i64,
    ) !CommitPosition {
        const payload = switch (event) {
            .history_turn_committed => |value| value,
            else => return error.InvalidConversationEvent,
        };
        var work_id = if (payload.work_id) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (work_id) |value| mem_utils.free(alloc, value);
        try appendPersistedHistoryTurn(
            alloc,
            &self.log.dir,
            &self.conversation_writer,
            timestamp_ms,
            payload.turn,
        );
        self.writeFirstConversationTitle(alloc, payload.turn);
        if (self.conversation_writer.failure) |err| return err;
        if (work_id) |value| {
            if (self.state.last_subagent_work_id) |old| mem_utils.free(alloc, old);
            self.state.last_subagent_work_id = value;
            work_id = null;
        }
        const language_changed = !std.mem.eql(u8, self.state.conversation_language.view(), payload.conversation_language.view());
        self.state.conversation_language = payload.conversation_language;
        self.state.total_input_tokens = payload.total_input_tokens;
        self.state.total_output_tokens = payload.total_output_tokens;
        const position = self.finishConversationCommit(alloc, timestamp_ms);
        if (language_changed) {
            writeConversationMetadata(alloc, &self.log.dir, self.state) catch |err| {
                self.conversation_writer.failure = error.SessionPersistenceUncertain;
                telemetry.log(.err, "session", .{}, "history committed but language metadata failed session={s} err={s}", .{ self.active_id, @errorName(err) });
                return error.SessionPersistenceUncertain;
            };
        }
        if (self.conversation_writer.failure) |err| return err;
        return position;
    }

    fn writeFirstConversationTitle(self: *LoadedWritableSession, alloc: Allocator, turn: session.HistoryTurn) void {
        if (!self.freshly_started) return;
        // A generated title (or a user rename) that landed before the first
        // commit wins; the derived title only names an untitled session.
        const persisted = self.conversationTitle(alloc) catch |err| {
            telemetry.log(.err, "session", .{}, "derived session title check failed session={s} err={s}", .{ self.active_id, @errorName(err) });
            return;
        };
        defer if (persisted) |value| mem_utils.free(alloc, value);
        if (persisted != null) return;
        var display = session_display_metadata.deriveFromHistory(alloc, &.{turn}) catch return;
        defer display.deinit(alloc);
        const title = display.durableTitle() orelse return;
        _ = self.renameConversation(alloc, title) catch |err| {
            telemetry.log(.info, "session", .{}, "derived session title not persisted session={s} err={s}", .{ self.active_id, @errorName(err) });
        };
    }

    fn finishConversationCommit(self: *LoadedWritableSession, alloc: Allocator, timestamp_ms: i64) CommitPosition {
        if (self.state.recovery_checkpoint != null) {
            writeConversationRecoveryState(alloc, &self.log.dir, null, self.conversation_writer.last_seq, .{}) catch |err| {
                telemetry.event(.err, "session", "committed_turn_recovery_cleanup_failed", .{}, "session={s} err={s}", .{ self.active_id, @errorName(err) });
            };
            self.clearRecoveryCheckpoint(alloc);
        }
        self.state.updated_at_ms = timestamp_ms;
        self.position = .{
            .log_generation = self.position.log_generation,
            .through_seq = self.conversation_writer.last_seq,
            .through_event_id = randomIdentifier(),
            .through_event_log_bytes = self.conversation_writer.committed_bytes,
        };
        self.freshly_started = false;
        return self.position;
    }

    fn appendConversationMetadataEvent(
        self: *LoadedWritableSession,
        alloc: Allocator,
        event: SessionUpdate,
        timestamp_ms: i64,
    ) !CommitPosition {
        switch (event) {
            .preferences_changed => |patch| {
                var preferences = try self.state.preferences.dupe(alloc);
                errdefer preferences.deinit(alloc);
                if (patch.model) |model| {
                    const copy = try mem_utils.dupe(alloc, model);
                    mem_utils.free(alloc, preferences.model);
                    preferences.model = copy;
                }
                if (patch.provider) |provider| preferences.provider = provider;
                if (patch.effort) |effort| preferences.effort = effort;
                if (patch.fast_mode) |fast_mode| preferences.fast_mode = fast_mode;
                var proposed = self.state;
                proposed.preferences = preferences;
                proposed.updated_at_ms = timestamp_ms;
                try session_codec.validateState(proposed);
                try writeConversationMetadata(alloc, &self.log.dir, proposed);
                self.state.preferences.deinit(alloc);
                self.state.preferences = preferences;
            },
            .workspace_rebound => |rebound| {
                if (!std.mem.eql(
                    u8,
                    rebound.previous_workspace_root,
                    self.state.workspace_root,
                ) or std.mem.eql(
                    u8,
                    rebound.workspace_root,
                    self.state.workspace_root,
                )) {
                    return error.ImmutableSessionIdentity;
                }
                const workspace_root = try mem_utils.dupe(alloc, rebound.workspace_root);
                errdefer mem_utils.free(alloc, workspace_root);
                var proposed = self.state;
                proposed.workspace_root = workspace_root;
                proposed.updated_at_ms = timestamp_ms;
                try session_codec.validateState(proposed);
                try writeConversationMetadata(alloc, &self.log.dir, proposed);
                mem_utils.free(alloc, self.state.workspace_root);
                self.state.workspace_root = workspace_root;
            },
            else => return error.InvalidConversationEvent,
        }
        self.state.updated_at_ms = timestamp_ms;
        self.freshly_started = false;
        return self.position;
    }

    fn appendConversationUsageEvent(
        self: *LoadedWritableSession,
        alloc: Allocator,
        event: SessionUpdate,
        timestamp_ms: i64,
    ) !CommitPosition {
        const snapshot = switch (event) {
            .usage_checkpointed => |payload| payload.usage,
            else => return error.InvalidConversationEvent,
        };
        var next_usage = try session_usage.dupeSnapshotOwned(alloc, snapshot);
        errdefer next_usage.deinit(alloc);
        try session_usage_sidecar.write(
            alloc,
            &self.log.dir,
            self.active_id,
            snapshot,
        );
        if (self.state.usage) |*prior| prior.deinit(alloc);
        self.state.usage = next_usage;
        next_usage = undefined;
        self.state.updated_at_ms = timestamp_ms;
        return self.position;
    }

    fn appendConversationRecoveryEvent(
        self: *LoadedWritableSession,
        alloc: Allocator,
        event: SessionUpdate,
        timestamp_ms: i64,
    ) !CommitPosition {
        switch (event) {
            .recovery_checkpoint_set => |payload| {
                try writeConversationRecoveryState(
                    alloc,
                    &self.log.dir,
                    payload.checkpoint,
                    self.conversation_writer.last_seq,
                    if (builtin.is_test) self.test_recovery_replace_ops else .{},
                );
                var next_arena = std.heap.ArenaAllocator.init(alloc);
                errdefer mem_utils.deinit_arena(next_arena);
                const checkpoint = try dupeRecoveryCheckpointInArena(
                    next_arena.allocator(),
                    payload.checkpoint,
                );
                self.clearRecoveryCheckpoint(alloc);
                self.recovery_checkpoint_arena = next_arena;
                self.state.recovery_checkpoint = checkpoint;
            },
            .recovery_checkpoint_cleared => {
                try writeConversationRecoveryState(alloc, &self.log.dir, null, self.conversation_writer.last_seq, .{});
                self.clearRecoveryCheckpoint(alloc);
            },
            else => return error.InvalidConversationEvent,
        }
        self.state.updated_at_ms = timestamp_ms;
        return self.position;
    }

    pub fn replacePermissionState(
        self: *LoadedWritableSession,
        alloc: Allocator,
        permission_state: session_permission_state.State,
        timestamp_ms: i64,
    ) !void {
        try self.requireWritable();
        var next = try session_permission_state.dupe(alloc, permission_state);
        errdefer next.deinit(alloc);
        const bytes = try session_codec.encodePermissionState(alloc, next);
        defer mem_utils.free(alloc, bytes);
        io_mod.durableReplaceVerified(
            alloc,
            &self.log.dir,
            permission_state_file,
            bytes,
        ) catch |err| return self.recordWriteFailure(err);
        self.state.permission_state.deinit(alloc);
        self.state.permission_state = next;
        self.state.updated_at_ms = timestamp_ms;
        self.freshly_started = false;
    }
};

/// Preserves each call's exact error set while sharing one dynamic return ABI.
pub inline fn failLoadedWritableSession(err: anytype) @TypeOf(err)!LoadedWritableSession {
    return @errorCast(failLoadedWritableSessionDynamic(err));
}

noinline fn failLoadedWritableSessionDynamic(err: anyerror) anyerror!LoadedWritableSession {
    return err;
}

pub const Root = struct {
    sessions: ?io_mod.VerifiedDir,
    display_root: []u8,
    mode: OpenMode,
    history_cache: ?*ConversationHistoryCache = null,

    pub fn initFromHome(
        alloc: Allocator,
        home_path: []const u8,
        mode: OpenMode,
    ) !Root {
        const zio = io_mod.getIo();
        var home = std.Io.Dir.openDirAbsolute(zio, home_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (mode == .read_only) {
                    return .{
                        .sessions = null,
                        .display_root = try std.fs.path.join(
                            alloc,
                            &.{ home_path, profile_paths.root_dir_name, profile_paths.sessions_dir_name },
                        ),
                        .mode = mode,
                    };
                }
                std.Io.Dir.createDirAbsolute(zio, home_path, private_dir_permissions) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => {},
                    else => return create_err,
                };
                break :blk try std.Io.Dir.openDirAbsolute(zio, home_path, .{ .iterate = true });
            },
            else => return err,
        };
        defer home.close(zio);

        var durable_home = home.openDir(zio, profile_paths.root_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (mode == .read_only) {
                    return .{
                        .sessions = null,
                        .display_root = try std.fs.path.join(
                            alloc,
                            &.{ home_path, profile_paths.root_dir_name, profile_paths.sessions_dir_name },
                        ),
                        .mode = mode,
                    };
                }
                var verified_home = io_mod.VerifiedDir{
                    .dir = try std.Io.Dir.openDirAbsolute(zio, home_path, .{
                        .iterate = true,
                    }),
                };
                defer verified_home.close();
                const created = try io_mod.openOrCreateVerifiedPrivateDir(
                    &verified_home,
                    profile_paths.root_dir_name,
                );
                break :blk created.dir;
            },
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        defer durable_home.close(zio);
        if (mode == .writable) {
            durable_home.setPermissions(zio, private_dir_permissions) catch
                return error.PrivateStatePermissionsUnsupported;
        }
        try verifyPrivateDir(durable_home, mode);

        var sessions_dir = durable_home.openDir(zio, profile_paths.sessions_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (mode == .read_only) {
                    return .{
                        .sessions = null,
                        .display_root = try std.fs.path.join(
                            alloc,
                            &.{ home_path, profile_paths.root_dir_name, profile_paths.sessions_dir_name },
                        ),
                        .mode = mode,
                    };
                }
                var parent = io_mod.VerifiedDir{ .dir = durable_home };
                const created = try io_mod.openOrCreateVerifiedPrivateDir(
                    &parent,
                    profile_paths.sessions_dir_name,
                );
                break :blk created.dir;
            },
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        errdefer sessions_dir.close(zio);
        if (mode == .writable) {
            sessions_dir.setPermissions(zio, private_dir_permissions) catch
                return error.PrivateStatePermissionsUnsupported;
        }
        try verifyPrivateDir(sessions_dir, mode);
        const display_root = try io_mod.dirRealpathAlloc(alloc, sessions_dir, ".");
        errdefer mem_utils.free(alloc, display_root);
        const history_cache = try alloc.create(ConversationHistoryCache);
        history_cache.* = .{ .alloc = alloc };
        return .{
            .sessions = .{ .dir = sessions_dir },
            .display_root = display_root,
            .mode = mode,
            .history_cache = history_cache,
        };
    }

    pub fn deinit(self: *Root, alloc: Allocator) void {
        if (self.history_cache) |cache| {
            cache.deinit();
            alloc.destroy(cache);
        }
        if (self.sessions) |*dir| dir.close();
        mem_utils.free(alloc, self.display_root);
        self.* = undefined;
    }

    pub fn startConversationSession(
        self: *Root,
        alloc: Allocator,
        initial_state: session_codec.DurableSessionState,
        options: Options,
    ) !LoadedWritableSession {
        if (self.mode != .writable or self.sessions == null) {
            return failLoadedWritableSession(error.SessionStoreUnavailable);
        }
        try session_codec.validateState(initial_state);
        const sessions = &self.sessions.?;
        if (try entryExists(sessions, initial_state.id)) {
            return failLoadedWritableSession(error.SessionAlreadyExists);
        }

        const random = randomIdentifier();
        const suffix = std.fmt.bytesToHex(random, .lower);
        const staging_name = try std.fmt.allocPrint(alloc, "creating+{s}", .{suffix});
        defer mem_utils.free(alloc, staging_name);
        sessions.dir.createDir(
            io_mod.getIo(),
            staging_name,
            private_dir_permissions,
        ) catch return failLoadedWritableSession(error.SessionStartFailed);
        var unpublished = true;
        errdefer if (unpublished) {
            telemetry.log(.warn, "session", .{}, "session creation discarded unpublished state id={s}", .{initial_state.id});
            sessions.dir.deleteTree(io_mod.getIo(), staging_name) catch |err| {
                telemetry.log(.warn, "session", .{}, "session creation cleanup retained id={s} err={s}", .{ initial_state.id, @errorName(err) });
            };
        };

        var session_dir = try io_mod.openOrCreateVerifiedPrivateDir(sessions, staging_name);
        options.test_controls.lock(.session);
        var writer_lock = acquireLockWithDeadline(
            &session_dir,
            session_lock_file,
            true,
            options.session_lock_deadline_ms,
        ) catch |err| {
            session_dir.close();
            return mapSessionLockError(err);
        };
        const session_id = mem_utils.dupe(alloc, initial_state.id) catch |err| {
            writer_lock.release();
            session_dir.close();
            return err;
        };
        var writable = WritableSessionDir{
            .dir = session_dir,
            .writer_lock = writer_lock,
            .session_id = session_id,
        };
        writable.trackOwnerLiveness(alloc);
        var writable_owned = true;
        errdefer if (writable_owned) writable.deinit(alloc);
        var loaded = try createNativeSession(
            alloc,
            &writable,
            initial_state,
            options,
        );
        writable_owned = false;
        errdefer loaded.deinit(alloc);
        try io_mod.syncFile(loaded.conversation_writer.file);
        try io_mod.syncVerifiedDir(loaded.log.dir.dir);
        publishSessionDirectory(sessions.dir, staging_name, initial_state.id) catch |err| {
            if (err == error.PathAlreadyExists) return error.SessionAlreadyExists;
            telemetry.log(.err, "session", .{}, "session creation publication failed id={s} err={s}", .{ initial_state.id, @errorName(err) });
            return err;
        };
        unpublished = false;
        io_mod.syncVerifiedDir(sessions.dir) catch |err| {
            telemetry.log(.err, "session", .{}, "session creation retained published state id={s} durability=uncertain err={s}", .{ initial_state.id, @errorName(err) });
            return error.SessionStartFailed;
        };
        return loaded;
    }

    pub fn resumeForWrite(
        self: *Root,
        alloc: Allocator,
        session_id: []const u8,
        options: Options,
    ) !LoadedWritableSession {
        options.test_controls.lock(.session);
        var writable = try self.openWritableSessionDir(
            alloc,
            session_id,
            options.session_lock_deadline_ms,
        );
        errdefer writable.deinit(alloc);
        if (!try hasConversationMetadata(alloc, &writable.dir)) {
            return error.UnsupportedSessionSchema;
        }
        // A durable prepare decision owns canonical recovery even if the prior
        // process died before clearing it or just after publishing a tree head.
        try @import("background_turn_store.zig").recoverHandoffs(alloc, &writable.dir);
        return openConversationWritableSession(alloc, &writable);
    }

    pub fn loadReadOnly(
        self: *Root,
        alloc: Allocator,
        session_id: []const u8,
        _: Options,
    ) !session_codec.DurableSessionState {
        if (self.sessions == null) return error.SessionNotFound;
        var session_dir = openSessionDir(
            &self.sessions.?,
            session_id,
            .read_only,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
        defer session_dir.close();
        return (try loadConversationStateIfPresent(
            alloc,
            &session_dir,
            session_id,
        )) orelse error.UnsupportedSessionSchema;
    }

    /// Reads the immutable child-privacy bit from current session metadata.
    pub fn loadSubagentChildIdentity(
        self: *const Root,
        alloc: Allocator,
        session_id: []const u8,
    ) !bool {
        var sessions = self.sessions orelse return error.SessionNotFound;
        try session_layout.validateSessionId(session_id);
        var session_dir = openSessionDir(
            &sessions,
            session_id,
            .read_only,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
        defer session_dir.close();
        if (try hasConversationMetadata(alloc, &session_dir)) {
            const metadata_bytes = try readManagedFileAlloc(
                alloc,
                &session_dir,
                manifest_file,
                session_codec.max_session_metadata_bytes,
            );
            defer mem_utils.free(alloc, metadata_bytes);
            var metadata = try session_codec.decodeSessionMetadata(
                alloc,
                metadata_bytes,
            );
            defer metadata.deinit();
            if (!std.mem.eql(u8, metadata.value.id, session_id)) {
                return error.InvalidSessionMetadata;
            }
            return metadata.value.subagent_child;
        }
        return error.UnsupportedSessionSchema;
    }

    fn openWritableSessionDir(
        self: *Root,
        alloc: Allocator,
        session_id: []const u8,
        deadline_ms: u64,
    ) !WritableSessionDir {
        if (self.mode != .writable or self.sessions == null) return error.SessionNotFound;
        try session_layout.validateSessionId(session_id);
        var dir = openSessionDir(&self.sessions.?, session_id, .writable) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
        var writer_lock = acquireLockWithDeadline(
            &dir,
            session_lock_file,
            true,
            deadline_ms,
        ) catch |err| {
            dir.close();
            return mapSessionLockError(err);
        };
        const owned_id = mem_utils.dupe(alloc, session_id) catch |err| {
            writer_lock.release();
            dir.close();
            return err;
        };
        var writable = WritableSessionDir{
            .dir = dir,
            .writer_lock = writer_lock,
            .session_id = owned_id,
        };
        writable.trackOwnerLiveness(alloc);
        return writable;
    }

    fn entryExistsForTest(
        self: *Root,
        alloc: Allocator,
        session_id: []const u8,
        name: []const u8,
    ) !bool {
        _ = alloc;
        if (self.sessions == null) return false;
        var dir = openSessionDir(&self.sessions.?, session_id, .read_only) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer dir.close();
        return entryExists(&dir, name);
    }
};

fn publishSessionDirectory(parent: std.Io.Dir, staging: []const u8, target: []const u8) !void {
    if (comptime @import("builtin").os.tag != .macos) {
        return parent.renamePreserve(staging, parent, target, io_mod.getIo());
    }
    // Zig 0.16's Darwin preserve-rename uses hard links, which cannot publish directories.
    const Darwin = struct {
        extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
    };
    var staging_buffer: [256]u8 = undefined;
    var target_buffer: [256]u8 = undefined;
    const staging_z = try std.fmt.bufPrintZ(&staging_buffer, "{s}", .{staging});
    const target_z = try std.fmt.bufPrintZ(&target_buffer, "{s}", .{target});
    while (true) {
        try io_mod.getIo().checkCancel();
        const err = std.posix.errno(Darwin.renameatx_np(parent.handle, staging_z, parent.handle, target_z, 0x4));
        switch (err) {
            .SUCCESS => return,
            .INTR => continue,
            .EXIST, .NOTEMPTY => return error.PathAlreadyExists,
            .OPNOTSUPP, .NOSYS => return error.OperationUnsupported,
            else => {
                telemetry.log(.err, "session", .{}, "session directory publication failed errno={s}", .{@tagName(err)});
                return error.SessionStartFailed;
            },
        }
    }
}

fn validateLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..") or
        std.mem.indexOfAny(u8, name, "/\\") != null)
    {
        return error.SessionPathUnsafe;
    }
}

fn verifyPrivateDir(dir: std.Io.Dir, mode: OpenMode) !void {
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.SessionPathUnsafe;
    if (mode == .writable and (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn verifyManagedFile(file: std.Io.File, mode: OpenMode) !void {
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink > 1) return error.SessionPathUnsafe;
    // A read-only descriptor still owns its snapshot after atomic replacement
    // unlinks the old inode. Writable handles must remain linked to storage.
    if (mode == .writable and stat.nlink != 1) return error.SessionPathUnsafe;
    if (mode == .writable and (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn openSessionDir(
    sessions: *io_mod.VerifiedDir,
    session_id: []const u8,
    mode: OpenMode,
) !io_mod.VerifiedDir {
    try session_layout.validateSessionId(session_id);
    var dir = sessions.dir.openDir(io_mod.getIo(), session_id, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer dir.close(io_mod.getIo());
    if (mode == .writable) {
        dir.setPermissions(io_mod.getIo(), private_dir_permissions) catch
            return error.PrivateStatePermissionsUnsupported;
    }
    try verifyPrivateDir(dir, mode);
    return .{ .dir = dir };
}

fn openManagedFile(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    try validateLeaf(name);
    if (std.mem.eql(u8, name, events_file)) return session_tree.open_events(dir, mode);
    var file = io_mod.openFileNoFollow(dir.dir, name, .{
        .mode = mode,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.IsDir, error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    try verifyManagedFile(file, if (mode == .read_only) .read_only else .writable);
    return file;
}

fn createManagedFile(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
) !std.Io.File {
    try validateLeaf(name);
    var file = dir.dir.createFile(io_mod.getIo(), name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = private_file_permissions,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.IsDir, error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    file.setPermissions(io_mod.getIo(), private_file_permissions) catch
        return error.PrivateStatePermissionsUnsupported;
    try verifyManagedFile(file, .writable);
    return file;
}

fn entryExists(dir: *io_mod.VerifiedDir, name: []const u8) !bool {
    try validateLeaf(name);
    const stat = dir.dir.statFile(io_mod.getIo(), name, .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
        else => return err,
    };
    if (stat.kind != .file and stat.kind != .directory) return error.SessionPathUnsafe;
    if (stat.kind == .file and stat.nlink != 1) return error.SessionPathUnsafe;
    return true;
}

fn acquireLockWithDeadline(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    create: bool,
    deadline_ms: u64,
) !io_mod.TimedAdvisoryLock {
    if (create) {
        return io_mod.acquireTimedAdvisoryLock(dir, name, deadline_ms);
    }
    var file = try openManagedFile(dir, name, .read_write);
    errdefer file.close(io_mod.getIo());
    const started = io_mod.milliTimestamp();
    while (true) {
        const locked = file.tryLock(io_mod.getIo(), .exclusive) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            else => return err,
        };
        if (locked) return .{ .file = file };
        if (io_mod.milliTimestamp() - started >= deadline_ms) return error.LockBusy;
        try io_mod.sleep(10 * std.time.ns_per_ms);
    }
}

fn mapSessionLockError(err: anyerror) anyerror {
    return switch (err) {
        error.LockBusy => error.SessionBusy,
        error.LockUnsupported => error.SessionLockUnsupported,
        else => err,
    };
}

fn readManagedFileAlloc(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = try openManagedFile(dir, name, .read_only);
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => error.InvalidSessionFormat,
        else => err,
    };
}

fn randomIdentifier() Identifier {
    var id: Identifier = undefined;
    io_mod.getIo().random(&id);
    return id;
}

fn createNativeSession(
    alloc: Allocator,
    writable: *WritableSessionDir,
    initial_state: session_codec.DurableSessionState,
    _: Options,
) !LoadedWritableSession {
    var synthesized_usage: ?session_usage.Snapshot = null;
    if (initial_state.usage == null) {
        var fresh_usage = session_usage.Usage.initFresh();
        defer fresh_usage.deinit(alloc);
        synthesized_usage = try fresh_usage.snapshot(alloc);
    }
    defer if (synthesized_usage) |*usage| usage.deinit(alloc);

    var display = try session_display_metadata.deriveFromHistory(
        alloc,
        initial_state.history,
    );
    defer display.deinit(alloc);
    var conversation_writer = try createConversationStorage(alloc, &writable.dir, .{
        .id = initial_state.id,
        .origin_workspace_root = initial_state.origin_workspace_root,
        .workspace_root = initial_state.workspace_root,
        .created_at_ms = initial_state.created_at_ms,
        .updated_at_ms = initial_state.updated_at_ms,
        .conversation_language = initial_state.conversation_language.view(),
        .provider = initial_state.preferences.provider,
        .model = initial_state.preferences.model,
        .effort = initial_state.preferences.effort.label(),
        .fast_mode = initial_state.preferences.fast_mode,
        .title = display.durableTitle(),
        .subagent_child = initial_state.subagent_child,
    });
    errdefer conversation_writer.deinit();
    for (initial_state.history) |turn| {
        if (turn == .compacted_summary and conversation_writer.last_seq == 0) continue;
        try appendPersistedHistoryTurn(
            alloc,
            &writable.dir,
            &conversation_writer,
            initial_state.updated_at_ms,
            turn,
        );
    }

    var state = try initial_state.dupe(alloc);
    errdefer state.deinit(alloc);
    if (state.usage == null) {
        state.usage = synthesized_usage;
        synthesized_usage = null;
    }
    try writeConversationControlState(alloc, &writable.dir, state, conversation_writer.last_seq);
    const persisted_state = (try loadConversationStateIfPresent(
        alloc,
        &writable.dir,
        writable.session_id,
    )) orelse return error.InvalidSessionMetadata;
    state.deinit(alloc);
    state = persisted_state;
    const active_id = try mem_utils.dupe(alloc, writable.session_id);
    errdefer mem_utils.free(alloc, active_id);
    const generation = randomIdentifier();
    const position = CommitPosition{
        .log_generation = generation,
        .through_seq = conversation_writer.last_seq,
        .through_event_id = randomIdentifier(),
        .through_event_log_bytes = conversation_writer.committed_bytes,
    };
    conversation_writer.tree_dir = writable.dir;
    conversation_writer.meta_dir = writable.dir;
    conversation_writer.refreshDiscoveryProjection(alloc);
    const result = LoadedWritableSession{
        .active_id = active_id,
        .state = state,
        .conversation_writer = conversation_writer,
        .log = writable.*,
        .freshly_started = true,
        .position = position,
    };
    writable.* = undefined;
    return result;
}

pub fn durableStatesEqual(
    first: session_codec.DurableSessionState,
    second: session_codec.DurableSessionState,
) !bool {
    var first_buffer: [4096]u8 = undefined;
    var first_discard = std.Io.Writer.Discarding.init(&first_buffer);
    const first_summary = try session_codec.encodeState(
        first,
        &first_discard.writer,
    );
    var second_buffer: [4096]u8 = undefined;
    var second_discard = std.Io.Writer.Discarding.init(&second_buffer);
    const second_summary = try session_codec.encodeState(
        second,
        &second_discard.writer,
    );
    return first_summary.encoded_bytes == second_summary.encoded_bytes and
        std.mem.eql(
            u8,
            &first_summary.sha256,
            &second_summary.sha256,
        );
}

const TempRoot = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    root: Root,

    fn init(alloc: Allocator) !TempRoot {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io_mod.getIo(), "home", io_mod.private_dir_permissions);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer mem_utils.free(alloc, home);
        var root = try Root.initFromHome(alloc, home, .writable);
        errdefer root.deinit(alloc);
        return .{ .tmp = tmp, .home = home, .root = root };
    }

    fn deinit(self: *TempRoot, alloc: Allocator) void {
        self.root.deinit(alloc);
        mem_utils.free(alloc, self.home);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

test "managed session read-only snapshot survives durable replacement" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "managed file link counts require POSIX");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const old_bytes = "{\"title\":\"before replacement\"}\n";
    const new_bytes = "{\"title\":\"after replacement\"}\n";
    try io_mod.durableReplaceVerified(alloc, &dir, manifest_file, old_bytes);

    var snapshot = try openManagedFile(&dir, manifest_file, .read_only);
    defer snapshot.close(std.testing.io);
    try std.testing.expectEqual(@as(u64, 1), (try snapshot.stat(std.testing.io)).nlink);
    try io_mod.durableReplaceVerified(alloc, &dir, manifest_file, new_bytes);

    try std.testing.expectEqual(@as(u64, 0), (try snapshot.stat(std.testing.io)).nlink);
    try verifyManagedFile(snapshot, .read_only);
    try std.testing.expectError(error.SessionPathUnsafe, verifyManagedFile(snapshot, .writable));
    const snapshot_bytes = try io_mod.readFileToEnd(alloc, &snapshot, 1024);
    defer alloc.free(snapshot_bytes);
    try std.testing.expectEqualStrings(old_bytes, snapshot_bytes);

    var current = try openManagedFile(&dir, manifest_file, .read_only);
    defer current.close(std.testing.io);
    try std.testing.expectEqual(@as(u64, 1), (try current.stat(std.testing.io)).nlink);
    try verifyManagedFile(current, .writable);
    const current_bytes = try io_mod.readFileToEnd(alloc, &current, 1024);
    defer alloc.free(current_bytes);
    try std.testing.expectEqualStrings(new_bytes, current_bytes);
}

test "managed session files reject hardlinked descriptors and paths" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "hardlink validation requires POSIX");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    try io_mod.durableReplaceVerified(alloc, &dir, manifest_file, "{\"title\":\"linked\"}\n");
    const file = try openManagedFile(&dir, manifest_file, .read_only);
    defer file.close(std.testing.io);
    try dir.dir.hardLink(manifest_file, dir.dir, "alias.json", std.testing.io, .{});

    try std.testing.expectEqual(@as(u64, 2), (try file.stat(std.testing.io)).nlink);
    try std.testing.expectError(error.SessionPathUnsafe, verifyManagedFile(file, .read_only));
    try std.testing.expectError(error.SessionPathUnsafe, verifyManagedFile(file, .writable));
    for ([_]std.Io.Dir.OpenFileOptions.Mode{ .read_only, .read_write }) |mode| {
        try std.testing.expectError(error.SessionPathUnsafe, openManagedFile(&dir, manifest_file, mode));
        try std.testing.expectError(error.SessionPathUnsafe, openManagedFile(&dir, "alias.json", mode));
    }
}

test "managed session files reject symlinks and nonregular paths" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "managed path validation requires POSIX");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const outside_bytes = "{\"title\":\"untouched target\"}\n";
    try io_mod.durableReplaceVerified(alloc, &dir, "outside.json", outside_bytes);
    try dir.dir.symLink(std.testing.io, "outside.json", manifest_file, .{});

    for ([_]std.Io.Dir.OpenFileOptions.Mode{ .read_only, .read_write }) |mode| {
        try std.testing.expectError(error.SessionPathUnsafe, openManagedFile(&dir, manifest_file, mode));
    }
    const actual_bytes = try readManagedFileAlloc(alloc, &dir, "outside.json", 1024);
    defer alloc.free(actual_bytes);
    try std.testing.expectEqualStrings(outside_bytes, actual_bytes);

    try dir.dir.deleteFile(std.testing.io, manifest_file);
    try dir.dir.createDir(std.testing.io, manifest_file, private_dir_permissions);
    for ([_]std.Io.Dir.OpenFileOptions.Mode{ .read_only, .read_write }) |mode| {
        try std.testing.expectError(error.SessionPathUnsafe, openManagedFile(&dir, manifest_file, mode));
    }
}

test "managed session writable files require private permissions" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "private file modes require POSIX");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const file = try createManagedFile(&dir, manifest_file);
    defer file.close(std.testing.io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try file.stat(std.testing.io)).permissions.toMode() & 0o777);
    try verifyManagedFile(file, .writable);
    try file.setPermissions(std.testing.io, .fromMode(0o644));

    try verifyManagedFile(file, .read_only);
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, verifyManagedFile(file, .writable));
    const read_only = try openManagedFile(&dir, manifest_file, .read_only);
    defer read_only.close(std.testing.io);
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, openManagedFile(&dir, manifest_file, .read_write));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), (try file.stat(std.testing.io)).permissions.toMode() & 0o777);

    try file.setPermissions(std.testing.io, private_file_permissions);
    const writable = try openManagedFile(&dir, manifest_file, .read_write);
    defer writable.close(std.testing.io);
    try verifyManagedFile(writable, .writable);
}

test "root init rejects symlinked durable and sessions roots" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "outside");
        tmp.dir.symLink(
            io_mod.getIo(),
            "../outside",
            "home/.reirin",
            .{ .is_directory = true },
        ) catch |err| switch (err) {
            error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
            else => return err,
        };
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);

        try std.testing.expectError(
            error.SessionPathUnsafe,
            Root.initFromHome(alloc, home, .writable),
        );
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        try tmp.dir.createDirPath(io_mod.getIo(), "outside");
        tmp.dir.symLink(
            io_mod.getIo(),
            "../../outside",
            "home/.reirin/sessions",
            .{ .is_directory = true },
        ) catch |err| switch (err) {
            error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
            else => return err,
        };
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);

        try std.testing.expectError(
            error.SessionPathUnsafe,
            Root.initFromHome(alloc, home, .writable),
        );
    }
}

fn testState(alloc: Allocator, id: []const u8, updated_at_ms: i64) !session_codec.DurableSessionState {
    return .{
        .id = try mem_utils.dupe(alloc, id),
        .origin_workspace_root = try mem_utils.dupe(alloc, "/tmp/reirin-plan-03"),
        .workspace_root = try mem_utils.dupe(alloc, "/tmp/reirin-plan-03"),
        .created_at_ms = 10,
        .updated_at_ms = updated_at_ms,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = try mem_utils.dupe(alloc, "test/model"),
            .effort = types.ReasoningEffort.literal("high"),
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

test "conversation writer preserves a suffix written outside its ownership" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |checkpoint| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{ .read = true });
        var writer = try ConversationWriter.init(alloc, file);
        defer writer.deinit();
        try writer.appendHistoryTurn(alloc, 1, .{ .assistant = .{
            .user = .{ .text = @constCast("accepted request") },
            .assistant = @constCast("accepted answer"),
        } });
        const external = try session_event.encodeConversationFrame(alloc, .{
            .seq = writer.last_seq + 1,
            .timestamp_ms = 2,
            .event = .{ .context_checkpoint = .{
                .covers_through_seq = writer.last_seq,
                .summary = "another writer's accepted context",
            } },
        });
        defer alloc.free(external);
        try file.writePositionalAll(std.testing.io, external, writer.committed_bytes);
        try io_mod.syncFile(file);
        const before = try alloc.alloc(u8, @intCast(try file.length(std.testing.io)));
        defer alloc.free(before);
        try std.testing.expectEqual(before.len, try file.readPositionalAll(std.testing.io, before, 0));
        const turn: types.HistoryTurn = if (checkpoint)
            .{ .compacted_summary = .{ .summary = @constCast("stale checkpoint"), .removed_turn_count = 1, .compaction_count = 1 } }
        else
            .{ .assistant = .{ .user = .{ .text = @constCast("stale request") }, .assistant = @constCast("stale answer") } };
        try std.testing.expectError(error.SessionWriterChanged, writer.appendHistoryTurn(alloc, 3, turn));
        try std.testing.expectEqual(before.len, try file.length(std.testing.io));
        const after = try alloc.alloc(u8, before.len);
        defer alloc.free(after);
        try std.testing.expectEqual(after.len, try file.readPositionalAll(std.testing.io, after, 0));
        try std.testing.expectEqualSlices(u8, before, after);
    }
}

test "conversation writer rolls back failed sync and refuses uncertain continuation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |checkpoint| {
        for ([_]bool{ false, true }) |fail_rollback| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{ .read = true });
            var writer = try ConversationWriter.init(alloc, file);
            defer writer.deinit();
            try writer.appendHistoryTurn(alloc, 10, .{ .assistant = .{
                .user = .{ .text = @constCast("accepted request") },
                .assistant = @constCast("accepted answer"),
            } });
            const prior = try writer.readAllForTest(alloc);
            defer alloc.free(prior);
            const SyncFault = struct {
                calls: usize = 0,
                fail_rollback: bool,

                fn sync(ctx: ?*anyopaque, target: std.Io.File) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx.?));
                    self.calls += 1;
                    if (self.calls == 1 or (self.fail_rollback and self.calls == 2)) return error.InjectedSyncFailure;
                    try io_mod.syncFile(target);
                }
            };
            var fault = SyncFault{ .fail_rollback = fail_rollback };
            writer.test_sync_ops = .{ .ctx = &fault, .sync_file = SyncFault.sync };
            const turn: types.HistoryTurn = if (checkpoint)
                .{ .compacted_summary = .{ .summary = @constCast("failed summary"), .removed_turn_count = 1, .compaction_count = 1 } }
            else
                .{ .assistant = .{ .user = .{ .text = @constCast("failed request") }, .assistant = @constCast("failed answer") } };
            try std.testing.expectError(
                if (fail_rollback) error.SessionPersistenceUncertain else error.InjectedSyncFailure,
                writer.appendHistoryTurn(alloc, 11, turn),
            );
            try std.testing.expectEqual(@as(usize, 2), fault.calls);
            try std.testing.expectEqual(prior.len, try file.length(std.testing.io));
            try std.testing.expectEqual(@as(u64, 3), writer.last_seq);
            const after = try writer.readAllForTest(alloc);
            defer alloc.free(after);
            try std.testing.expectEqualSlices(u8, prior, after);
            if (fail_rollback) {
                try std.testing.expectError(error.SessionPersistenceUncertain, writer.appendHistoryTurn(alloc, 12, turn));
                try std.testing.expectEqual(@as(usize, 2), fault.calls);
            } else {
                try writer.appendHistoryTurn(alloc, 12, turn);
                try std.testing.expect(writer.committed_bytes > prior.len);
            }
        }
    }
}

test "owner liveness marker reports unclean exit and clears on clean close" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "owner-liveness", 10);
    defer initial.deinit(alloc);

    // A fresh start sees no leftover marker and writes its own while open.
    {
        var started = try temp.root.startConversationSession(alloc, initial, .{});
        try std.testing.expect(!started.log.previous_owner_died);
        try std.testing.expect(try entryExists(&started.log.dir, owner_live_file));
        const marker_bytes = try readManagedFileAlloc(alloc, &started.log.dir, owner_live_file, 256);
        defer alloc.free(marker_bytes);
        var marker = try std.json.parseFromSlice(struct { pid: u32, opened_at_ms: i64 }, alloc, marker_bytes, .{});
        defer marker.deinit();
        const expected_pid: u32 = if (comptime builtin.os.tag == .windows)
            std.os.windows.GetCurrentProcessId()
        else
            @intCast(std.c.getpid());
        try std.testing.expectEqual(expected_pid, marker.value.pid);
        started.deinit(alloc);
    }
    // The clean close removed the marker, so the next open sees no death.
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{ .session_lock_deadline_ms = 0 });
        try std.testing.expect(!resumed.log.previous_owner_died);
        resumed.deinit(alloc);
    }
    // A leftover marker simulates an owner that never reached deinit.
    {
        var dir = try openSessionDir(&temp.root.sessions.?, initial.id, .writable);
        defer dir.close();
        try io_mod.durableReplaceVerified(alloc, &dir, owner_live_file, "{\"pid\":0,\"opened_at_ms\":1}\n");
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{ .session_lock_deadline_ms = 0 });
        try std.testing.expect(resumed.log.previous_owner_died);
        resumed.deinit(alloc);
    }
    // A clean close after the detection clears the signal again.
    var reopened = try temp.root.resumeForWrite(alloc, initial.id, .{ .session_lock_deadline_ms = 0 });
    try std.testing.expect(!reopened.log.previous_owner_died);
    reopened.deinit(alloc);
}

test "parked session refuses history and control mutations" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "parked-writes", 10);
    defer initial.deinit(alloc);
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    loaded.log.park();
    try std.testing.expectError(error.SessionWriterParked, loaded.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = initial.conversation_language,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .turn = .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("answer") } },
    } }, 2));
    try std.testing.expectError(error.SessionWriterParked, loaded.appendEvent(alloc, .{ .preferences_changed = .{ .fast_mode = true } }, 2));
    try std.testing.expectError(error.SessionWriterParked, loaded.commitContextCompaction(alloc, .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 }, null, null, 2));
}

test "writable resume releases ownership when metadata allocation fails" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "resume-allocation", 10);
    defer initial.deinit(alloc);
    var started = try temp.root.startConversationSession(alloc, initial, .{});
    started.deinit(alloc);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, temp.root.resumeForWrite(failing.allocator(), initial.id, .{ .session_lock_deadline_ms = 0 }));
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{ .session_lock_deadline_ms = 0 });
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings(initial.id, resumed.active_id);
}

test "turn checklist survives reopening for completed and interrupted turns" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "checklist-roundtrip", 10);
    defer initial.deinit(alloc);
    const steps = [_]types.TurnChecklistStep{
        .{ .key = "parser", .label = "Fix parser test", .state = .done, .points = 3 },
        .{ .key = "readme", .label = "Update README", .state = .pending },
    };
    const checklist: types.TurnChecklist = .{ .goal = "Fix the package", .steps = &steps };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{ .user = .{ .text = @constCast("fix it") }, .assistant = @constCast("Should I push?"), .execution = .{ .checklist = checklist } } },
        } }, 20);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .interrupted = .{ .user = .{ .text = @constCast("keep going") }, .execution = .{ .checklist = checklist } } },
        } }, 21);
    }
    var restored = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), restored.history.len);
    for ([_]?types.TurnChecklist{ restored.history[0].assistant.execution.checklist, restored.history[1].interrupted.execution.checklist }) |saved| {
        try std.testing.expectEqualStrings("Fix the package", saved.?.goal);
        try std.testing.expectEqual(@as(usize, 2), saved.?.steps.len);
        try std.testing.expectEqual(types.TurnChecklistState.done, saved.?.steps[0].state);
        try std.testing.expectEqualStrings("Update README", saved.?.steps[1].label);
        try std.testing.expectEqual(types.TurnChecklistState.pending, saved.?.steps[1].state);
        try std.testing.expectEqual(@as(?u8, 3), saved.?.steps[0].points);
        try std.testing.expectEqual(@as(?u8, null), saved.?.steps[1].points);
    }
}

test "first commit never persists the fallback placeholder as a title" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);

    // An unusable first prompt (a bare path reads as slash-command-only) must
    // not persist the fallback title, or later title generation could never
    // name the session.
    var initial = try testState(alloc, "fallback-title-skipped", 10);
    defer initial.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .interrupted = .{ .user = .{ .text = @constCast("/tmp/reirin-trace.md") } } },
        } }, 20);
        const title = try loaded.conversationTitle(alloc);
        defer if (title) |value| alloc.free(value);
        try std.testing.expect(title == null);
    }

    // A usable first prompt still derives and persists a title.
    var second = try testState(alloc, "derived-title-kept", 10);
    defer second.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, second, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{ .user = .{ .text = @constCast("refactor the renderer") }, .assistant = @constCast("done") } },
        } }, 20);
        const title = try loaded.conversationTitle(alloc);
        defer if (title) |value| alloc.free(value);
        try std.testing.expectEqualStrings("refactor the renderer", title.?);
    }
}

test "native creation persists only literal derived titles" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        text: []const u8,
        image: bool = false,
        durable_title: ?[]const u8 = null,
        origin: session_display_metadata.TitleOrigin,
    }{
        .{ .text = "[Image #7]", .image = true, .origin = .image_fallback },
        .{ .text = "   ", .origin = .untitled_fallback },
        .{ .text = "Image session", .durable_title = "Image session", .origin = .literal },
        .{ .text = "Untitled session", .durable_title = "Untitled session", .origin = .literal },
    };
    {
        for (cases) |case| {
            var temp = try TempRoot.init(alloc);
            defer temp.deinit(alloc);
            var initial = try testState(alloc, "typed-title-boundary", 20);
            defer initial.deinit(alloc);
            // Path-only attachments are valid history; the runtime
            // create/save/resume regression separately verifies snapshot bytes.
            var images = [_]types.ImageAttachment{.{
                .id = 7,
                .path = @constCast("/tmp/title-boundary.png"),
                .media_type = @constCast("image/png"),
            }};
            const history = [_]session.HistoryTurn{.{ .assistant = .{
                .user = .{ .text = @constCast(case.text), .images = if (case.image) &images else &.{} },
                .assistant = @constCast("preserved reply"),
            } }};
            initial.history = try session.snapshotOwnedContextHistory(alloc, &history);
            const events = blk: {
                var loaded = try temp.root.startConversationSession(alloc, initial, .{});
                defer loaded.deinit(alloc);
                const title = try loaded.conversationTitle(alloc);
                defer if (title) |value| alloc.free(value);
                if (case.durable_title) |expected| {
                    try std.testing.expectEqualStrings(expected, title orelse return error.TestExpectedLiteralTitle);
                } else {
                    try std.testing.expect(title == null);
                }
                break :blk try loaded.conversation_writer.readAllForTest(alloc);
            };
            defer alloc.free(events);

            var reopened = try temp.root.resumeForWrite(alloc, initial.id, .{});
            defer reopened.deinit(alloc);
            const title = try reopened.conversationTitle(alloc);
            defer if (title) |value| alloc.free(value);
            if (case.durable_title) |expected| {
                try std.testing.expectEqualStrings(expected, title orelse return error.TestExpectedLiteralTitle);
            } else {
                try std.testing.expect(title == null);
            }
            try std.testing.expectEqualStrings(case.text, reopened.state.history[0].assistant.user.text);
            try std.testing.expectEqualStrings("preserved reply", reopened.state.history[0].assistant.assistant);
            try std.testing.expectEqual(@as(usize, if (case.image) 1 else 0), reopened.state.history[0].assistant.user.images.len);
            var display = try session_display_metadata.deriveFromHistory(alloc, reopened.state.history);
            defer display.deinit(alloc);
            try std.testing.expectEqual(case.origin, display.title_origin);
            const reopened_events = try reopened.conversation_writer.readAllForTest(alloc);
            defer alloc.free(reopened_events);
            try std.testing.expectEqualStrings(events, reopened_events);
        }
    }
}

test "conversation load retains history and qualifies missing or corrupt accounting" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |missing| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "accounting-recovery", 10);
        defer initial.deinit(alloc);
        initial.history = try alloc.alloc(session.HistoryTurn, 1);
        initial.history[0] = try session.makeAssistantTurn(alloc, "saved request", "saved answer");
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        loaded.deinit(alloc);
        var dir = try openSessionDir(&temp.root.sessions.?, initial.id, .read_only);
        defer dir.close();
        if (missing) {
            try dir.dir.deleteFile(std.testing.io, session_usage_sidecar.sidecar_file);
        } else {
            try io_mod.durableReplaceVerified(alloc, &dir, session_usage_sidecar.sidecar_file, "{broken accounting");
        }
        var restored = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer restored.deinit(alloc);
        try std.testing.expectEqualStrings("saved answer", restored.history[0].assistant.assistant);
        try std.testing.expect(restored.usage != null);
        try std.testing.expectEqual(session_usage.Availability.incomplete, restored.usage.?.billing);
        try std.testing.expectEqual(@as(usize, 1), restored.usage.?.incidents.len);
        if (!missing) {
            const retained = try readManagedFileAlloc(alloc, &dir, session_usage_sidecar.sidecar_file, 1024);
            defer alloc.free(retained);
            try std.testing.expectEqualStrings("{broken accounting", retained);
        }
    }
}

test "conversation writer repairs torn records and incomplete turns before continuing" {
    const alloc = std.testing.allocator;
    const pending_user = session_event.testFrame(4, 11, "\"user\":{\"text\":\"unfinished request\"}");
    const pending_call = session_event.testFrame(5, 11, "\"tool_call\":{\"call_id\":\"unfinished-call\",\"tool_name\":\"command\",\"arguments_json\":\"{}\"}");
    const torn = "{\"schema_version\":";
    for ([_][]const u8{ torn, pending_user, pending_user ++ pending_call ++ torn }) |suffix| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var valid_bytes: u64 = 0;
        {
            const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
            var writer = try ConversationWriter.init(alloc, file);
            defer writer.deinit();
            try writer.appendHistoryTurn(alloc, 10, .{ .assistant = .{
                .user = .{ .text = @constCast("saved request") },
                .assistant = @constCast("saved answer"),
            } });
            valid_bytes = writer.committed_bytes;
            try file.writePositionalAll(std.testing.io, suffix, valid_bytes);
        }
        {
            const file = try tmp.dir.openFile(std.testing.io, events_file, .{ .mode = .read_write });
            var writer = try ConversationWriter.init(alloc, file);
            defer writer.deinit();
            try std.testing.expectEqual(valid_bytes, writer.committed_bytes);
            try std.testing.expectEqual(valid_bytes, try file.length(std.testing.io));
            try std.testing.expectEqual(@as(u64, 3), writer.last_seq);
            try std.testing.expectEqual(@as(usize, 0), writer.pendingToolCallCount());
            try writer.appendHistoryTurn(alloc, 12, .{ .assistant = .{
                .user = .{ .text = @constCast("next request") },
                .assistant = @constCast("next answer"),
            } });
        }
        const file = try tmp.dir.openFile(std.testing.io, events_file, .{ .mode = .read_write });
        var reopened = try ConversationWriter.init(alloc, file);
        defer reopened.deinit();
        try std.testing.expectEqual(@as(u64, 6), reopened.last_seq);
        var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
        const history = try loadConversationHistoryRange(alloc, &dir, 0, 2);
        defer session.freeHistoryTurnSlice(alloc, history);
        try std.testing.expectEqual(@as(usize, 2), history.len);
        try std.testing.expectEqualStrings("saved answer", history[0].assistant.assistant);
        try std.testing.expectEqualStrings("next answer", history[1].assistant.assistant);
    }
}

test "conversation writer initialization leaves file ownership with caller on failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "invalid\n");
    var failed = false;
    if (ConversationWriter.init(std.testing.allocator, file)) |value| {
        var writer = value;
        writer.deinit();
    } else |_| {
        failed = true;
    }
    const still_open = std.c.fcntl(file.handle, std.c.F.GETFD) != -1;
    if (still_open) file.close(std.testing.io);
    try std.testing.expect(failed);
    try std.testing.expect(still_open);
}

test "conversation writer flattens a canonical history turn" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{
        .read = true,
        .truncate = true,
    });
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();

    var calls = [_]types.ToolCall{.{
        .id = "call-shell",
        .name = "shell",
        .arguments_json = "{\"command\":\"printf done\"}",
        .provider_result = "{\"native\":true}",
        .provenance = .provider_executed,
    }};
    var feedback = [_][]u8{@constCast("inspect the result")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-shell"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("done"),
        .output_handle = @constCast("result-shell.txt"),
        .output_bytes = 4,
        .stored_output_bytes = 4,
        .permission_feedback = &feedback,
        .command_output_replay = .{ .available = .{
            .handle = @constCast("reirin-command-replay-test.bin"),
            .framed_bytes = 42,
        } },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Running it."),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    var images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/session/images/image-1-aaaaaaaaaaaaaaaa.bin"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/session/images/image-1-aaaaaaaaaaaaaaaa.bin"),
        .snapshot_sha256 = @constCast("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
    }};
    try writer.appendHistoryTurn(alloc, 10, .{ .assistant = .{
        .user = .{
            .text = @constCast("Run the command."),
            .images = &images,
        },
        .assistant = @constCast("It completed."),
        .execution = .{ .tool_steps = &steps },
    } });

    const bytes = try writer.readAllForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, bytes, "\n"));
    try std.testing.expectEqual(@as(u64, 6), writer.last_seq);
    try std.testing.expectEqual(@as(usize, 0), writer.pendingToolCallCount());
    try std.testing.expect(std.mem.find(
        u8,
        bytes,
        "\"snapshot_path\":\"images/image-1-aaaaaaaaaaaaaaaa.bin\"",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        bytes,
        "\"snapshot_path\":\"/tmp/session/images",
    ) == null);
}

test "root session creation stays outside discovery while preparing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "unpublished-session", 10);
    defer initial.deinit(alloc);
    const Probe = struct {
        root: *Root,
        observed: bool = false,
        visible: bool = false,
        failure: ?anyerror = null,

        fn lock(context: ?*anyopaque, _: LockKind) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.observed = true;
            self.visible = entryExists(&self.root.sessions.?, "unpublished-session") catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var probe = Probe{ .root = &temp.root };
    var loaded = try temp.root.startConversationSession(alloc, initial, .{
        .test_controls = .{ .context = &probe, .lock_fn = Probe.lock },
    });
    defer loaded.deinit(alloc);
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.observed);
    try std.testing.expect(!probe.visible);
    try std.testing.expect(try entryExists(&temp.root.sessions.?, initial.id));
    try std.testing.expectEqualStrings(initial.id, loaded.active_id);
    var saved = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings(initial.id, saved.id);
}

test "root session creation never replaces a racing target" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "racing-session", 10);
    defer initial.deinit(alloc);
    const Probe = struct {
        root: *Root,
        created: bool = false,
        failure: ?anyerror = null,

        fn lock(context: ?*anyopaque, _: LockKind) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.root.sessions.?.dir.createDir(std.testing.io, "racing-session", private_dir_permissions) catch |err| {
                if (err != error.PathAlreadyExists) self.failure = err;
                return;
            };
            self.created = true;
        }
    };
    var probe = Probe{ .root = &temp.root };
    if (temp.root.startConversationSession(alloc, initial, .{
        .test_controls = .{ .context = &probe, .lock_fn = Probe.lock },
    })) |value| {
        var loaded = value;
        loaded.deinit(alloc);
        return error.ExpectedSessionCollision;
    } else |err| try std.testing.expectEqual(error.SessionAlreadyExists, err);
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.created);
    var preserved = try openSessionDir(&temp.root.sessions.?, initial.id, .read_only);
    defer preserved.close();
    var entries = preserved.dir.iterate();
    try std.testing.expect((try entries.next(std.testing.io)) == null);
}

test "root session creation allocation failures leave no published state" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "allocation-session", 10);
    defer initial.deinit(alloc);
    var measured = std.testing.FailingAllocator.init(alloc, .{});
    var expected_state = blk: {
        var successful = try temp.root.startConversationSession(measured.allocator(), initial, .{});
        defer successful.deinit(measured.allocator());
        break :blk try successful.state.dupe(alloc);
    };
    defer expected_state.deinit(alloc);
    try temp.root.sessions.?.dir.deleteTree(std.testing.io, initial.id);
    for (0..measured.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (temp.root.startConversationSession(failing.allocator(), initial, .{})) |value| {
            var loaded = value;
            {
                defer loaded.deinit(failing.allocator());
                // The discovery projection is advisory. Its allocation failure
                // must not invalidate otherwise complete canonical state.
                try std.testing.expect(!try entryExists(&loaded.log.dir, discovery_projection.file_name));
                try std.testing.expect(try durableStatesEqual(expected_state, loaded.state));
                var persisted = try temp.root.loadReadOnly(alloc, initial.id, .{});
                defer persisted.deinit(alloc);
                try std.testing.expect(try durableStatesEqual(expected_state, persisted));
            }
            try temp.root.sessions.?.dir.deleteTree(std.testing.io, initial.id);
        } else |err| {
            // Existing allocating JSON writers surface allocation loss as WriteFailed.
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        var entries = temp.root.sessions.?.dir.iterate();
        try std.testing.expect((try entries.next(std.testing.io)) == null);
    }
}

test "conversation cancellation provenance survives checkpoint resume range and archive replay" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for (std.enums.values(types.CancellationOrigin)) |origin| {
        for ([_]bool{ false, true }) |checkpoint| {
            var temp = try TempRoot.init(alloc);
            defer temp.deinit(alloc);
            var initial = try testState(alloc, "cancellation-provenance", 10);
            defer initial.deinit(alloc);
            var steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("earlier reply") }};
            const user: types.UserTurn = .{ .text = @constCast("request") };
            {
                var loaded = try temp.root.startConversationSession(alloc, initial, .{});
                defer loaded.deinit(alloc);
                if (checkpoint) {
                    _ = try loaded.commitContextCompaction(alloc, .{
                        .summary = @constCast("Earlier context."),
                        .removed_turn_count = 0,
                        .compaction_count = 1,
                    }, .{
                        .user = user,
                        .assistant = @constCast(""),
                        .execution = .{ .tool_steps = &steps },
                    }, .{ .tool_steps = 1 }, 20);
                }
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = .literal("en"),
                    .total_input_tokens = 1,
                    .total_output_tokens = 1,
                    .turn = .{ .interrupted = .{
                        .user = user,
                        .assistant = @constCast("partial reply"),
                        .execution = .{ .tool_steps = if (checkpoint) &.{} else &steps },
                        .cancellation_origin = origin,
                    } },
                } }, 30);
            }
            var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
            defer resumed.deinit(alloc);
            try std.testing.expectEqual(@as(usize, if (checkpoint) 2 else 1), resumed.state.history.len);
            const active = resumed.state.history[if (checkpoint) 1 else 0].interrupted;
            try std.testing.expectEqual(origin, active.cancellation_origin);
            try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, active.terminal_reason);
            try std.testing.expectEqualStrings("partial reply", active.assistant.?);
            const range = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
            defer session.freeHistoryTurnSlice(alloc, range);
            try std.testing.expectEqual(@as(usize, 1), range.len);
            try std.testing.expectEqual(origin, range[0].interrupted.cancellation_origin);
            try std.testing.expectEqualStrings("earlier reply", range[0].interrupted.execution.tool_steps[0].assistant.?);
            const archive = try loadConversationArchive(alloc, &resumed.log.dir);
            defer session.freeHistoryTurnSlice(alloc, archive);
            try std.testing.expectEqual(origin, archive[archive.len - 1].interrupted.cancellation_origin);
            var readonly = try temp.root.loadReadOnly(alloc, initial.id, .{});
            defer readonly.deinit(alloc);
            try std.testing.expectEqual(origin, readonly.history[readonly.history.len - 1].interrupted.cancellation_origin);
        }
    }
}

test "conversation preserves standalone replies across completion and interruption" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const Outcome = enum { completed, cancelled, failed, active_call };
    for ([_]bool{ false, true }) |with_replay| {
        for (std.enums.values(Outcome)) |outcome| {
            var temp = try TempRoot.init(alloc);
            defer temp.deinit(alloc);
            var initial = try testState(alloc, "standalone-replies", 10);
            defer initial.deinit(alloc);
            const replay: types.ProviderReplay = .{
                .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test-model" },
                .parts_json = "[{\"type\":\"reasoning\",\"text\":\"private state\"}]",
            };
            var steps = [_]types.ToolExecutionStep{.{
                .assistant = @constCast("earlier reply"),
                .provider_replay = if (with_replay) replay else null,
            }};
            const user: types.UserTurn = .{ .text = @constCast("request") };
            const turn: types.HistoryTurn = if (outcome == .completed) .{ .assistant = .{
                .user = user,
                .assistant = @constCast("current reply"),
                .execution = .{ .tool_steps = &steps },
            } } else .{ .interrupted = .{
                .user = user,
                .assistant = @constCast("partial reply"),
                .execution = .{ .tool_steps = &steps },
                .terminal_reason = if (outcome == .failed) .failed else .cancelled,
                .tool_call = if (outcome == .active_call) .{ .id = "pending", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" } else null,
            } };
            {
                var loaded = try temp.root.startConversationSession(alloc, initial, .{});
                defer loaded.deinit(alloc);
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = .literal("en"),
                    .total_input_tokens = 1,
                    .total_output_tokens = 1,
                    .turn = turn,
                } }, 20);
            }
            var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
            defer resumed.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 1), resumed.history.len);
            const execution = switch (resumed.history[0]) {
                .assistant => |entry| blk: {
                    try std.testing.expectEqual(Outcome.completed, outcome);
                    try std.testing.expectEqualStrings("current reply", entry.assistant);
                    break :blk entry.execution;
                },
                .interrupted => |entry| blk: {
                    try std.testing.expectEqualStrings("partial reply", entry.assistant.?);
                    try std.testing.expectEqual(outcome == .active_call, entry.tool_call != null);
                    try std.testing.expectEqual(if (outcome == .failed) types.InterruptedTerminalReason.failed else .cancelled, entry.terminal_reason);
                    break :blk entry.execution;
                },
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
            try std.testing.expectEqualStrings("earlier reply", execution.tool_steps[0].assistant.?);
            try std.testing.expectEqual(with_replay, execution.tool_steps[0].provider_replay != null);
            if (execution.tool_steps[0].provider_replay) |saved| try std.testing.expectEqualStrings(replay.parts_json, saved.parts_json);
            try std.testing.expectEqual(@as(usize, 0), execution.tool_steps[0].tool_calls.len);
        }
    }
}

test "standalone steering preserves step boundaries with and without a checkpoint" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |checkpoint| {
        try checkStandaloneSteering(checkpoint);
    }
}

fn checkStandaloneSteering(checkpoint: bool) !void {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_replay| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "standalone-steering", 10);
        defer initial.deinit(alloc);
        const replay: types.ProviderReplay = .{
            .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test-model" },
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"private state\"}]",
        };
        var steps = [_]types.ToolExecutionStep{.{
            .assistant = @constCast("earlier reply"),
            .provider_replay = if (with_replay) replay else null,
        }};
        var steering = [_]types.PersistedSteering{.{
            .text = @constCast("human update"),
            .after_tool_step_count = 1,
        }};
        const user: types.UserTurn = .{ .text = @constCast("request") };
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            if (checkpoint) {
                _ = try loaded.commitContextCompaction(alloc, .{
                    .summary = @constCast("<context_handoff>Earlier reply.</context_handoff>"),
                    .removed_turn_count = 0,
                    .compaction_count = 1,
                }, .{
                    .user = user,
                    .assistant = @constCast(""),
                    .execution = .{ .tool_steps = &steps, .steering = &steering },
                }, .{ .tool_steps = 1 }, 20);
                steering[0].after_tool_step_count = 0;
            }
            _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 1,
                .total_output_tokens = 1,
                .turn = .{ .assistant = .{
                    .user = user,
                    .assistant = @constCast("final reply"),
                    .execution = .{
                        .tool_steps = if (checkpoint) &.{} else &steps,
                        .steering = &steering,
                    },
                } },
            } }, 30);
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, if (checkpoint) 2 else 1), resumed.state.history.len);
        const active = resumed.state.history[if (checkpoint) 1 else 0].assistant;
        try std.testing.expectEqualStrings("final reply", active.assistant);
        try std.testing.expectEqual(@as(usize, if (checkpoint) 0 else 1), active.execution.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 1), active.execution.steering.len);
        try std.testing.expectEqual(@as(usize, if (checkpoint) 0 else 1), active.execution.steering[0].after_tool_step_count);
        try std.testing.expect(active.execution.steering[0].assistant_prefix == null);
        try std.testing.expectEqualStrings("human update", active.execution.steering[0].text);
        const archive = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, archive);
        const execution = archive[0].assistant.execution;
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqualStrings("earlier reply", execution.tool_steps[0].assistant.?);
        try std.testing.expectEqual(with_replay, execution.tool_steps[0].provider_replay != null);
        if (execution.tool_steps[0].provider_replay) |saved| try std.testing.expectEqualStrings(replay.parts_json, saved.parts_json);
        try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
        try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
        try std.testing.expect(execution.steering[0].assistant_prefix == null);
    }
}

test "takeExecution frees provider replay on allocation failure" {
    for ([_]bool{ false, true }) |standalone_response| try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator, standalone: bool) !void {
            var builder = ConversationTurnBuilder.init(alloc);
            defer builder.deinit();
            try builder.begin(.{ .text = "request" });
            try builder.appendAssistant(.{
                .text = "earlier reply",
                .standalone_response = standalone,
                .provider_replay = .{
                    .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test-model" },
                    .parts_json = "[{\"type\":\"reasoning\",\"text\":\"private state\"}]",
                },
            });
            try builder.appendSteering(.{ .text = "human update" });
            const execution = try builder.takeExecution(&.{.{
                .path = @constCast("result.txt"),
                .tool_call_id = @constCast("call-1"),
                .tool_name = @constCast("read_file"),
            }}, null, .{ .goal = "goal", .steps = &.{.{ .key = "k", .label = "Step", .state = .done }} }, null, null);
            defer types.freeExecutionMemory(alloc, execution);
            try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
            try std.testing.expect(execution.tool_steps[0].provider_replay != null);
            try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
            try std.testing.expectEqual(@as(usize, 1), execution.files.len);
        }
    }.run, .{standalone_response});
}

test "standalone checkpoint boundaries do not create empty replies" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "standalone-checkpoint", 10);
    defer initial.deinit(alloc);
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("older reply") },
        .{ .assistant = @constCast("recent reply") },
    };
    const user: types.UserTurn = .{ .text = @constCast("request") };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.commitContextCompaction(alloc, .{
            .summary = @constCast("<context_handoff>Earlier context.</context_handoff>"),
            .removed_turn_count = 0,
            .compaction_count = 1,
        }, .{ .user = user, .assistant = @constCast(""), .execution = .{ .tool_steps = &steps } }, .{ .tool_steps = 1 }, 20);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{ .user = user, .assistant = @constCast("final reply"), .execution = .{ .tool_steps = steps[1..] } } },
        } }, 30);
    }
    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), resumed.state.history.len);
    const active = resumed.state.history[1].assistant;
    try std.testing.expectEqual(@as(usize, 1), active.execution.tool_steps.len);
    try std.testing.expectEqualStrings("recent reply", active.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings("final reply", active.assistant);
    const archive = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
    defer session.freeHistoryTurnSlice(alloc, archive);
    try std.testing.expectEqual(@as(usize, 2), archive[0].assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings("older reply", archive[0].assistant.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings("recent reply", archive[0].assistant.execution.tool_steps[1].assistant.?);
}

test "writable resume restores conversation language and continues the sequence" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-write-resume", 10);
    defer initial.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("fr"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("first question") },
                .assistant = @constCast("first answer"),
            } },
        } }, 20);
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(u64, 3), resumed.conversation_writer.last_seq);
        try std.testing.expectEqualStrings("fr", resumed.state.conversation_language.view());
        _ = try resumed.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("fr"),
            .total_input_tokens = 2,
            .total_output_tokens = 2,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("second question") },
                .assistant = @constCast("second answer"),
            } },
        } }, 30);
    }

    var loaded = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.history.len);
    try std.testing.expectEqualStrings("fr", loaded.conversation_language.view());
    try std.testing.expectEqualStrings("first question", loaded.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("first answer", loaded.history[0].assistant.assistant);
    try std.testing.expectEqualStrings("second question", loaded.history[1].assistant.user.text);
    try std.testing.expectEqualStrings("second answer", loaded.history[1].assistant.assistant);
}

test "cache-free metadata changes rewrite metadata without conversation records" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-metadata", 10);
    defer initial.deinit(alloc);
    var committed_bytes: u64 = 0;
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        committed_bytes = loaded.conversation_writer.committed_bytes;
        _ = try loaded.appendEvent(alloc, .{ .preferences_changed = .{
            .model = @constCast("updated/model"),
            .fast_mode = true,
        } }, 20);
        try std.testing.expect(try loaded.renameConversation(alloc, "renamed session"));
        const title = (try loaded.conversationTitle(alloc)) orelse
            return error.TestExpectedConversationTitle;
        defer alloc.free(title);
        try std.testing.expectEqualStrings("renamed session", title);
        try std.testing.expectEqual(
            committed_bytes,
            loaded.conversation_writer.committed_bytes,
        );
    }

    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("updated/model", resumed.preferences.model);
    try std.testing.expect(resumed.preferences.fast_mode);
}

test "cache-free usage checkpoints stay outside conversation history" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-usage", 10);
    defer initial.deinit(alloc);
    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    try usage.recordCommittedLines(9, 4);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    var committed_bytes: u64 = 0;
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        committed_bytes = loaded.conversation_writer.committed_bytes;
        _ = try loaded.appendEvent(alloc, .{
            .usage_checkpointed = .{ .usage = snapshot },
        }, 20);
        try std.testing.expectEqual(
            committed_bytes,
            loaded.conversation_writer.committed_bytes,
        );
        try std.testing.expect(loaded.freshly_started);
    }

    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 9), resumed.usage.?.lines_added);
    try std.testing.expectEqual(@as(u64, 4), resumed.usage.?.lines_removed);
    try std.testing.expectEqual(@as(usize, 0), resumed.history.len);
}

test "recovery ask marker stays sticky across resumes and follows the checkpoint lifecycle" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "recovery-ask-marker", 10);
    defer initial.deinit(alloc);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 20);
        try std.testing.expect(!recoveryWasAsked(&loaded.log.dir));
        markRecoveryAsked(alloc, &loaded.log.dir);
        try std.testing.expect(recoveryWasAsked(&loaded.log.dir));
    }
    // The marker survives a clean close: a later resume still sees it.
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(u64, 7), resumed.state.recovery_checkpoint.?.turn_id);
        try std.testing.expect(recoveryWasAsked(&resumed.log.dir));
        // A fresh checkpoint resets the suppression.
        _ = try resumed.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 30);
        try std.testing.expect(!recoveryWasAsked(&resumed.log.dir));
        // Clearing the checkpoint clears the marker.
        markRecoveryAsked(alloc, &resumed.log.dir);
        _ = try resumed.appendEvent(alloc, .{
            .recovery_checkpoint_cleared = .{},
        }, 31);
        try std.testing.expect(!recoveryWasAsked(&resumed.log.dir));
    }
    var cleared = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.recovery_checkpoint == null);
}

test "recovery checkpoint spills oversized tool outputs and reload restores them" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-spill", 10);
    defer initial.deinit(alloc);

    const big = try alloc.alloc(u8, recovery_checkpoint_inline_output_max_bytes * 2);
    defer alloc.free(big);
    @memset(big, 'x');
    @memcpy(big[big.len / 2 .. big.len / 2 + 12], "MIDDLEMARKER");
    @memcpy(big[big.len - 9 ..], "ENDMARKER");

    var calls = [_]types.ToolCall{
        .{ .id = "call-big", .name = "command", .arguments_json = "{}" },
        .{ .id = "call-small", .name = "command", .arguments_json = "{}" },
        .{ .id = "call-truncated", .name = "command", .arguments_json = "{}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call-big"),
            .tool_name = @constCast("command"),
            .status = .success,
            .output = big,
            .output_bytes = big.len,
            .stored_output_bytes = big.len,
        },
        .{
            .tool_call_id = @constCast("call-small"),
            .tool_name = @constCast("command"),
            .status = .success,
            .output = @constCast("tiny output"),
            .output_bytes = 11,
            .stored_output_bytes = 11,
        },
        .{
            .tool_call_id = @constCast("call-truncated"),
            .tool_name = @constCast("command"),
            .status = .success,
            .output = @constCast("TRUNCATED-INLINE"),
            .output_handle = @constCast("result-command-0000000000000000-0000000000000000.txt"),
            .preview = @constCast("truncated preview"),
            .output_bytes = 100000,
            .stored_output_bytes = 100000,
            .truncated = true,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 20);
        const bytes = try readManagedFileAlloc(
            alloc,
            &loaded.log.dir,
            recovery_checkpoint_file,
            session_codec.max_recovery_checkpoint_bytes + 128,
        );
        defer alloc.free(bytes);
        // The spilled middle body and the truncated inline body stay out of the file.
        try std.testing.expect(std.mem.find(u8, bytes, "MIDDLEMARKER") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "TRUNCATED-INLINE") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "result-command-") != null);
        try std.testing.expect(std.mem.find(u8, bytes, "tiny output") != null);
        try std.testing.expect(bytes.len < big.len);
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const restored = resumed.state.recovery_checkpoint.?;
        const restored_results = restored.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(big.len, restored_results[0].output.len);
        try std.testing.expect(std.mem.find(u8, restored_results[0].output, "MIDDLEMARKER") != null);
        try std.testing.expect(std.mem.endsWith(u8, restored_results[0].output, "ENDMARKER"));
        try std.testing.expectEqualStrings("tiny output", restored_results[1].output);
        // Truncated results restore as their stored-result XML preview placeholder.
        try std.testing.expectEqualStrings(
            "<tool_result_preview handle=\"result-command-0000000000000000-0000000000000000.txt\" stored_bytes=\"100000\">\n" ++
                "truncated preview\n" ++
                "</tool_result_preview>",
            restored_results[2].output,
        );
    }
}

test "unpersistable recovery checkpoint keeps the previous durable checkpoint" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const first = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    const oversized_source = try alloc.alloc(u8, session_codec.max_recovery_checkpoint_bytes);
    defer alloc.free(oversized_source);
    @memset(oversized_source, 'a');
    const Fail = struct {
        reached: bool = false,

        fn sync(context: ?*anyopaque, _: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.reached = true;
            return error.InjectedSyncFailure;
        }
    };
    // Oversized bytes and a failed replace sync must both leave the update
    // successful, advance in-memory state, and keep the prior durable file.
    for ([_]bool{ true, false }) |oversized| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "conversation-recovery-retained", 10);
        defer initial.deinit(alloc);
        var next = first;
        next.turn_id = 9;
        next.assistant_source = if (oversized) oversized_source else @constCast("newer partial");
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = first } }, 20);
            var fault: Fail = .{};
            if (!oversized) loaded.test_recovery_replace_ops = .{ .ctx = &fault, .sync_file = Fail.sync };
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = next } }, 21);
            try std.testing.expectEqual(!oversized, fault.reached);
            try std.testing.expectEqual(@as(u64, 9), loaded.state.recovery_checkpoint.?.turn_id);
            const bytes = try readManagedFileAlloc(
                alloc,
                &loaded.log.dir,
                recovery_checkpoint_file,
                session_codec.max_recovery_checkpoint_bytes + 128,
            );
            defer alloc.free(bytes);
            try std.testing.expect(std.mem.find(u8, bytes, "\"turn_id\":7") != null);
            try std.testing.expect(std.mem.find(u8, bytes, "\"turn_id\":9") == null);
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(u64, 7), resumed.state.recovery_checkpoint.?.turn_id);
    }
}

test "tool-result spill keeps an over-cap checkpoint persistable and resumable" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-rescue", 10);
    defer initial.deinit(alloc);

    // Seventeen 4 MiB results would serialize past the 64 MiB cap if kept inline.
    const result_count = 17;
    const output_len = 4 * 1024 * 1024;
    var outputs: [result_count][]u8 = undefined;
    for (&outputs, 0..) |*slot, index| {
        slot.* = try alloc.alloc(u8, output_len);
        @memset(slot.*, @as(u8, @intCast('a' + index)));
    }
    defer for (outputs) |bytes| alloc.free(bytes);

    var calls: [result_count]types.ToolCall = undefined;
    var results: [result_count]types.PersistedToolResult = undefined;
    for (&calls, &results, 0..) |*call, *result, index| {
        const id = try std.fmt.allocPrint(alloc, "call-big-{d}", .{index});
        call.* = .{ .id = id, .name = "command", .arguments_json = "{}" };
        result.* = .{
            .tool_call_id = id,
            .tool_name = @constCast("command"),
            .status = .success,
            .output = outputs[index],
            .output_bytes = output_len,
            .stored_output_bytes = output_len,
        };
    }
    defer for (calls) |call| alloc.free(call.id);
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 20);
        const bytes = try readManagedFileAlloc(
            alloc,
            &loaded.log.dir,
            recovery_checkpoint_file,
            session_codec.max_recovery_checkpoint_bytes + 128,
        );
        defer alloc.free(bytes);
        try std.testing.expect(bytes.len < 1024 * 1024);
        try std.testing.expect(std.mem.find(u8, bytes, "result-command-") != null);
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const restored = resumed.state.recovery_checkpoint.?.execution.tool_steps[0].tool_results;
        try std.testing.expectEqual(result_count, restored.len);
        for (restored, 0..) |result, index| {
            try std.testing.expectEqual(output_len, result.output.len);
            try std.testing.expectEqual(@as(u8, @intCast('a' + index)), result.output[0]);
            try std.testing.expectEqual(@as(u8, @intCast('a' + index)), result.output[output_len - 1]);
        }
    }
}

test "committed edit diff snapshots spill out of the conversation log" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-diff-spill", 10);
    defer initial.deinit(alloc);

    const snapshot_half = file_presentation_inline_max_bytes / 2 + 1024;
    const previous = try alloc.alloc(u8, snapshot_half);
    defer alloc.free(previous);
    @memset(previous, 'o');
    @memcpy(previous[previous.len - 9 ..], "OLDMARKER");
    const after = try alloc.alloc(u8, snapshot_half);
    defer alloc.free(after);
    @memset(after, 'n');
    @memcpy(after[after.len - 9 ..], "NEWMARKER");

    var diff_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .deletion, .old_line = 1, .text = @constCast("old line") },
        .{ .kind = .addition, .new_line = 1, .text = @constCast("new line") },
    };
    var calls = [_]types.ToolCall{.{ .id = "call-edit", .name = "edit_file", .arguments_json = "{\"path\":\"src/a.zig\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_handle = @constCast("result-edit_file-aaaa1111.txt"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = @constCast("src/a.zig"),
            .kind = .edited,
            .lines = &diff_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = previous,
            .after_content = after,
            .lifecycle_id = .{ .turn_id = 1, .call_id = @constCast("call-edit") },
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn = types.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("change the file") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };

    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = turn,
        } }, 20);

        // The log frame references the artifact; the snapshots stay out of it.
        const log_bytes = try readManagedFileAlloc(alloc, &loaded.log.dir, events_file, 1024 * 1024);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, "\"content_handle\":\"diff-") != null);
        try std.testing.expect(std.mem.find(u8, log_bytes, "OLDMARKER") == null);
        try std.testing.expect(std.mem.find(u8, log_bytes, "NEWMARKER") == null);
    }

    // Resume restores the handle, not the inline contents.
    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    const restored = resumed.state.history[0].assistant.execution.tool_steps[0].tool_results[0];
    const presentation = restored.committed_file_presentation orelse
        return error.TestExpectedPresentation;
    const handle = presentation.content_handle orelse return error.TestExpectedHandle;
    try std.testing.expect(result_store.isDiffContentHandle(handle));
    try std.testing.expect(presentation.previous_content == null);
    try std.testing.expect(presentation.after_content == null);
    try std.testing.expectEqual(@as(usize, 2), presentation.lines.len);

    // The artifact resolves back to the exact snapshots.
    const session_base = try io_mod.dirRealpathAlloc(alloc, resumed.log.dir.dir, ".");
    defer alloc.free(session_base);
    const result_dir = try std.fs.path.join(alloc, &.{ session_base, "tool-results" });
    defer alloc.free(result_dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        result_dir,
        .tool_results,
        .read_only,
    );
    defer capability.deinit();
    var pack = try result_store.loadDiffContentManaged(
        alloc,
        &capability,
        "call-edit",
        handle,
    );
    defer pack.deinit(alloc);
    try std.testing.expectEqualStrings(previous, pack.previous_content.?);
    try std.testing.expectEqualStrings(after, pack.after_content.?);
}

test "committed edit spill projection propagates allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{
        .iterate = true,
        .follow_symlinks = false,
    }) };
    defer dir.close();
    const content = "snapshot-content-0123456789abcdef\n" ** 250;
    const result = types.PersistedToolResult{
        .tool_call_id = @constCast("call-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = "src/a.zig",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = content,
            .after_content = content,
        },
    };
    var capability: ?session_child_store.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        spillResultFilePresentation(failing.allocator(), &dir, &capability, .{}, result),
    );
    try std.testing.expect(failing.has_induced_failure);
}

test "recovery checkpoint output spill propagates allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{
        .iterate = true,
        .follow_symlinks = false,
    }) };
    defer dir.close();
    const output = "checkpoint-output-0123456789abcdef\n" ** 500;
    const result = types.PersistedToolResult{
        .tool_call_id = @constCast("call-shell"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
    };
    var capability: ?session_child_store.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        projectRecoveryResult(failing.allocator(), &dir, &capability, .{}, result),
    );
}

test "native session seed returns the persisted diff snapshot representation" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "native-seed-diff-spill", 10);
    defer initial.deinit(alloc);
    const content = "native-seed-snapshot-0123456789abcdef\n" ** 250;
    var calls = [_]types.ToolCall{.{
        .id = "seed-edit",
        .name = "edit_file",
        .arguments_json = "{}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("seed-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_handle = @constCast("result-edit_file-seed.txt"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = "src/a.zig",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = content,
            .after_content = content,
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("seed history") },
        .assistant = @constCast("seeded"),
        .execution = .{ .tool_steps = &steps },
    } }};
    initial.history = try session.snapshotOwnedContextHistory(alloc, &history);

    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    const presentation = loaded.state.history[0].assistant.execution.tool_steps[0].tool_results[0].committed_file_presentation.?;
    try std.testing.expect(presentation.previous_content == null);
    try std.testing.expect(presentation.after_content == null);
    try std.testing.expect(presentation.content_handle != null);
    var persisted = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer persisted.deinit(alloc);
    try std.testing.expect(try durableStatesEqual(loaded.state, persisted));
}

test "small committed edit snapshots stay inline in the conversation log" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-diff-inline", 10);
    defer initial.deinit(alloc);

    var diff_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = @constCast("new line") },
    };
    var calls = [_]types.ToolCall{.{ .id = "call-edit", .name = "edit_file", .arguments_json = "{\"path\":\"src/a.zig\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_handle = @constCast("result-edit_file-bbbb2222.txt"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = @constCast("src/a.zig"),
            .kind = .edited,
            .lines = &diff_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = @constCast("small old"),
            .after_content = @constCast("small new"),
            .lifecycle_id = .{ .turn_id = 1, .call_id = @constCast("call-edit") },
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn = types.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("change the file") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };

    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = turn,
        } }, 20);

        const log_bytes = try readManagedFileAlloc(alloc, &loaded.log.dir, events_file, 1024 * 1024);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, "small old") != null);
        try std.testing.expect(std.mem.find(u8, log_bytes, "\"content_handle\":null") != null);
    }

    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    const presentation = resumed.state.history[0].assistant.execution.tool_steps[0].tool_results[0].committed_file_presentation orelse
        return error.TestExpectedPresentation;
    try std.testing.expect(presentation.content_handle == null);
    try std.testing.expectEqualStrings("small old", presentation.previous_content.?);
    try std.testing.expectEqualStrings("small new", presentation.after_content.?);
}

test "recovery checkpoint spills diff snapshots into the result store" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-diff-spill", 10);
    defer initial.deinit(alloc);

    const snapshot_half = file_presentation_inline_max_bytes / 2 + 1024;
    const previous = try alloc.alloc(u8, snapshot_half);
    defer alloc.free(previous);
    @memset(previous, 'o');
    @memcpy(previous[previous.len - 9 ..], "OLDMARKER");
    const after = try alloc.alloc(u8, snapshot_half);
    defer alloc.free(after);
    @memset(after, 'n');
    @memcpy(after[after.len - 9 ..], "NEWMARKER");

    var diff_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = @constCast("new line") },
    };
    var calls = [_]types.ToolCall{.{ .id = "call-edit", .name = "edit_file", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .committed_file_presentation = .{
            .path = @constCast("src/a.zig"),
            .kind = .edited,
            .lines = &diff_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = previous,
            .after_content = after,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("call-edit") },
        },
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 20);
        const bytes = try readManagedFileAlloc(
            alloc,
            &loaded.log.dir,
            recovery_checkpoint_file,
            session_codec.max_recovery_checkpoint_bytes + 128,
        );
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "\"content_handle\":\"diff-") != null);
        try std.testing.expect(std.mem.find(u8, bytes, "OLDMARKER") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "NEWMARKER") == null);
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const restored = resumed.state.recovery_checkpoint.?.execution.tool_steps[0].tool_results[0];
        const presentation = restored.committed_file_presentation orelse
            return error.TestExpectedPresentation;
        const handle = presentation.content_handle orelse return error.TestExpectedHandle;
        try std.testing.expect(presentation.previous_content == null);
        const session_base = try io_mod.dirRealpathAlloc(alloc, resumed.log.dir.dir, ".");
        defer alloc.free(session_base);
        const result_dir = try std.fs.path.join(alloc, &.{ session_base, "tool-results" });
        defer alloc.free(result_dir);
        var capability = try session_child_store.SessionChildCapability.initLegacyRoute(
            alloc,
            result_dir,
            .tool_results,
            .read_only,
        );
        defer capability.deinit();
        var pack = try result_store.loadDiffContentManaged(
            alloc,
            &capability,
            "call-edit",
            handle,
        );
        defer pack.deinit(alloc);
        try std.testing.expectEqualStrings(previous, pack.previous_content.?);
        try std.testing.expectEqualStrings(after, pack.after_content.?);
    }
}

test "recovery checkpoint spill failure keeps the result inline" {
    // The failure is the blocked result-store route, not a flush boundary.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-spill-failure", 10);
    defer initial.deinit(alloc);

    const big = try alloc.alloc(u8, recovery_checkpoint_inline_output_max_bytes * 2);
    defer alloc.free(big);
    @memset(big, 'y');
    @memcpy(big[big.len / 2 .. big.len / 2 + 12], "MIDDLEMARKER");
    @memcpy(big[big.len - 9 ..], "ENDMARKER");

    var calls = [_]types.ToolCall{.{ .id = "call-big", .name = "command", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-big"),
        .tool_name = @constCast("command"),
        .status = .success,
        .output = big,
        .output_bytes = big.len,
        .stored_output_bytes = big.len,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);

    // Block the result store: tool-results exists as a regular file.
    const session_path = try std.fs.path.join(alloc, &.{ temp.home, ".reirin", "sessions", initial.id });
    defer alloc.free(session_path);
    var session_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), session_path, .{});
    defer session_dir.close(io_mod.getIo());
    var bogus = try session_dir.createFile(io_mod.getIo(), "tool-results", .{});
    bogus.close(io_mod.getIo());

    // The store failure must not block the checkpoint write.
    _ = try loaded.appendEvent(alloc, .{
        .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
    }, 20);
    const bytes = try readManagedFileAlloc(
        alloc,
        &loaded.log.dir,
        recovery_checkpoint_file,
        session_codec.max_recovery_checkpoint_bytes + 128,
    );
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "MIDDLEMARKER") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "ENDMARKER") != null);
}

test "committed conversation supersedes recovery after interrupted cleanup" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-stale-recovery", 10);
    defer initial.deinit(alloc);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{
            .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
        }, 20);
        // Model a process death after the durable conversation append but
        // before recovery cleanup by using the writer at that boundary.
        try loaded.conversation_writer.appendHistoryTurn(alloc, 30, .{ .assistant = .{
            .user = checkpoint.user,
            .assistant = @constCast("finished answer"),
        } });
    }
    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), resumed.state.history.len);
    try std.testing.expectEqual(@as(?session_codec.RecoveryCheckpoint, null), resumed.state.recovery_checkpoint);
}

test "branch user metadata stays out of main-shaped records and survives resume" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "branch-user-metadata", 10);
    defer initial.deinit(alloc);
    const user: types.UserTurn = .{ .text = @constCast("review this"), .skills = &.{"review"}, .presentation_id = "draft-origin-7", .root_turn_id = 3 };
    var checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 4,
        .user = .{ .text = @constCast("continue the request"), .skills = &.{"zig"}, .root_turn_id = 4 },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
        .skill_ambiguities = &.{"shared"},
        .skill_selection_captured = true,
    };
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        try loaded.conversation_writer.appendHistoryTurn(alloc, 20, .{ .assistant = .{ .user = user, .assistant = @constCast("done") } });
        _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 30);
        // Older strict decoders reject these keys anywhere in a durable record.
        for ([_][]const u8{ events_file, recovery_checkpoint_file }) |name| {
            const bytes = try readManagedFileAlloc(alloc, &loaded.log.dir, name, session_codec.max_recovery_checkpoint_bytes);
            defer alloc.free(bytes);
            for ([_][]const u8{ "\"skills\"", "presentation_id", "root_turn_id", "skill_ambiguities", "skill_selection_captured" }) |key| {
                try std.testing.expect(std.mem.find(u8, bytes, key) == null);
            }
        }
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const restored = resumed.state.history[0].assistant.user;
        try std.testing.expectEqualStrings("review", restored.skills[0]);
        try std.testing.expectEqualStrings("draft-origin-7", restored.presentation_id.?);
        try std.testing.expectEqual(@as(?u64, 3), restored.root_turn_id);
        const recovered = resumed.state.recovery_checkpoint.?;
        try std.testing.expectEqualStrings("zig", recovered.user.skills[0]);
        try std.testing.expectEqual(@as(?u64, 4), recovered.user.root_turn_id);
        try std.testing.expectEqualStrings("shared", recovered.skill_ambiguities[0]);
        try std.testing.expect(recovered.skill_selection_captured);
        // Torn or garbage sidecars degrade to absent metadata, never failure.
        try io_mod.durableReplaceVerified(alloc, &resumed.log.dir, session_user_meta.user_file, "{\"t\":20,\"h\":\"0");
        try io_mod.durableReplaceVerified(alloc, &resumed.log.dir, session_user_meta.recovery_file, "\x00garbage");
    }
    {
        var damaged = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer damaged.deinit(alloc);
        try std.testing.expectEqualStrings("review this", damaged.state.history[0].assistant.user.text);
        try std.testing.expectEqual(@as(usize, 0), damaged.state.history[0].assistant.user.skills.len);
        try std.testing.expect(damaged.state.recovery_checkpoint.?.user.root_turn_id == null);
        // Earlier branch builds wrote the fields inline; those still load.
        checkpoint.user.presentation_id = "inline-origin";
        const inline_checkpoint = try session_codec.encodeRecoveryCheckpoint(alloc, checkpoint);
        defer alloc.free(inline_checkpoint);
        const bound = try std.fmt.allocPrint(alloc, "{{\"conversation_seq\":{d},\"checkpoint\":{s}}}\n", .{ damaged.conversation_writer.last_seq, inline_checkpoint });
        defer alloc.free(bound);
        try io_mod.durableReplaceVerified(alloc, &damaged.log.dir, recovery_checkpoint_file, bound);
    }
    var legacy = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer legacy.deinit(alloc);
    try std.testing.expectEqualStrings("inline-origin", legacy.state.recovery_checkpoint.?.user.presentation_id.?);
    try std.testing.expectEqualStrings("shared", legacy.state.recovery_checkpoint.?.skill_ambiguities[0]);
}

fn expectSameHistory(expected: []const session.HistoryTurn, actual: []const session.HistoryTurn) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .assistant => |w| {
                const g = got.assistant;
                try std.testing.expectEqualStrings(w.user.text, g.user.text);
                try std.testing.expectEqualStrings(w.assistant, g.assistant);
                try std.testing.expectEqual(w.execution.tool_steps.len, g.execution.tool_steps.len);
                for (w.execution.tool_steps, g.execution.tool_steps) |want_step, got_step| {
                    try std.testing.expectEqual(want_step.tool_calls.len, got_step.tool_calls.len);
                    for (want_step.tool_calls, got_step.tool_calls) |want_call, got_call| {
                        try std.testing.expectEqualStrings(want_call.id, got_call.id);
                        try std.testing.expectEqualStrings(want_call.arguments_json, got_call.arguments_json);
                    }
                    try std.testing.expectEqual(want_step.tool_results.len, got_step.tool_results.len);
                    for (want_step.tool_results, got_step.tool_results) |want_result, got_result| {
                        try std.testing.expectEqualStrings(want_result.tool_call_id, got_result.tool_call_id);
                        try std.testing.expectEqualStrings(want_result.output, got_result.output);
                        try std.testing.expectEqual(want_result.status, got_result.status);
                    }
                }
            },
            .interrupted => |w| {
                const g = got.interrupted;
                try std.testing.expectEqualStrings(w.user.text, g.user.text);
                try std.testing.expectEqual(w.terminal_reason, g.terminal_reason);
            },
            .compacted_summary => |w| {
                const g = got.compacted_summary;
                try std.testing.expectEqualStrings(w.summary, g.summary);
                try std.testing.expectEqual(w.removed_turn_count, g.removed_turn_count);
            },
        }
    }
}

/// Duplicates a history so it outlives the resumed session it came from.
fn dupeHistory(alloc: Allocator, history: []const session.HistoryTurn) ![]session.HistoryTurn {
    const copy = try alloc.alloc(session.HistoryTurn, history.len);
    var initialized: usize = 0;
    errdefer {
        for (copy[0..initialized]) |turn| session.freeHistoryTurn(alloc, turn);
        mem_utils.free(alloc, copy);
    }
    for (history, 0..) |turn, index| {
        copy[index] = try session.dupeHistoryTurn(alloc, turn);
        initialized += 1;
    }
    return copy;
}

fn cacheFileExists(alloc: Allocator, temp: *TempRoot, session_id: []const u8) !bool {
    const sessions = try profile_paths.sessionsDir(alloc, temp.home);
    defer mem_utils.free(alloc, sessions);
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, session_id, history_snapshot.file_name });
    defer mem_utils.free(alloc, path);
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    file.close(io_mod.getIo());
    return true;
}

fn cacheFileSize(alloc: Allocator, temp: *TempRoot, session_id: []const u8) !u64 {
    const sessions = try profile_paths.sessionsDir(alloc, temp.home);
    defer mem_utils.free(alloc, sessions);
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, session_id, history_snapshot.file_name });
    defer mem_utils.free(alloc, path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return file.length(io_mod.getIo());
}

fn deleteCacheFileForTest(alloc: Allocator, temp: *TempRoot, session_id: []const u8) !void {
    const sessions = try profile_paths.sessionsDir(alloc, temp.home);
    defer mem_utils.free(alloc, sessions);
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, session_id, history_snapshot.file_name });
    defer mem_utils.free(alloc, path);
    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path);
}

fn buildTwoTurnSession(alloc: Allocator, temp: *TempRoot, id: []const u8) !void {
    var initial = try testState(alloc, id, 10);
    defer initial.deinit(alloc);
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = initial.conversation_language,
        .total_input_tokens = 1,
        .total_output_tokens = 2,
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("first question") },
            .assistant = @constCast("first answer"),
        } },
    } }, 20);
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "command", .arguments_json = "{\"command\":\"ls\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("command"),
        .status = .success,
        .output = @constCast("listed"),
        .output_handle = @constCast("result-1.log"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = initial.conversation_language,
        .total_input_tokens = 3,
        .total_output_tokens = 4,
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("second question") },
            .assistant = @constCast("second answer"),
            .execution = .{ .tool_steps = &steps },
        } },
    } }, 30);
}

test "history snapshot cache builds on writable resume and replays identically" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    const id = "snapshot-identical";
    try buildTwoTurnSession(alloc, &temp, id);
    try std.testing.expect(!try cacheFileExists(alloc, &temp, id));

    // First resume builds the cache during the writable-open scan.
    var first = try temp.root.resumeForWrite(alloc, id, .{});
    const cached_history = try dupeHistory(alloc, first.state.history);
    defer session.freeHistoryTurnSlice(alloc, cached_history);
    first.deinit(alloc);
    try std.testing.expect(try cacheFileExists(alloc, &temp, id));

    // Second resume reads the cache. Verify via the source that the snapshot
    // verifies against the log, then compare history content.
    {
        const sessions = try profile_paths.sessionsDir(alloc, temp.home);
        defer alloc.free(sessions);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions, id });
        defer alloc.free(path);
        var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), path, .{});
        defer dir.close(io_mod.getIo());
        var verified_dir: io_mod.VerifiedDir = .{ .dir = dir };
        var log_file = try dir.openFile(io_mod.getIo(), events_file, .{});
        defer log_file.close(io_mod.getIo());
        const log_len = try log_file.length(io_mod.getIo());
        var verified = (try history_snapshot.openAndVerify(alloc, &verified_dir, id, log_file, log_len)).?;
        defer verified.deinit(alloc);
        try std.testing.expectEqual(log_len, verified.covered_log_bytes);
    }
    var second = try temp.root.resumeForWrite(alloc, id, .{});
    const snapshot_history = try dupeHistory(alloc, second.state.history);
    defer session.freeHistoryTurnSlice(alloc, snapshot_history);
    // A new turn commits only to the log; the next resume splices the log
    // suffix onto the cached prefix and re-tees the cache forward.
    const cache_size_before = try cacheFileSize(alloc, &temp, id);
    var third_state = try testState(alloc, id, 40);
    defer third_state.deinit(alloc);
    _ = try second.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = third_state.conversation_language,
        .total_input_tokens = 1,
        .total_output_tokens = 1,
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("mirror question") },
            .assistant = @constCast("mirror answer"),
        } },
    } }, 40);
    try std.testing.expectEqual(cache_size_before, try cacheFileSize(alloc, &temp, id));
    second.deinit(alloc);
    try expectSameHistory(cached_history, snapshot_history);

    var third = try temp.root.resumeForWrite(alloc, id, .{});
    // The suffix replay sees the appended turn without a rebuild.
    try expectSameHistory(snapshot_history, third.state.history[0..2]);
    try std.testing.expectEqual(@as(usize, 3), third.state.history.len);
    try std.testing.expectEqualStrings("mirror question", third.state.history[2].assistant.user.text);
    try std.testing.expect(try cacheFileSize(alloc, &temp, id) > cache_size_before);
    third.deinit(alloc);

    // Deleting the cache falls back to the full log replay with identical
    // content, and the writable resume rebuilds the cache.
    try deleteCacheFileForTest(alloc, &temp, id);
    var fourth = try temp.root.resumeForWrite(alloc, id, .{});
    defer fourth.deinit(alloc);
    try expectSameHistory(snapshot_history, fourth.state.history[0..2]);
    try std.testing.expectEqualStrings("mirror question", fourth.state.history[2].assistant.user.text);
    try std.testing.expect(try cacheFileExists(alloc, &temp, id));
}

test "history snapshot resume reads cached content over a middle-rewritten log" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    const id = "snapshot-consumed";
    try buildTwoTurnSession(alloc, &temp, id);

    var first = try temp.root.resumeForWrite(alloc, id, .{});
    first.deinit(alloc);
    try std.testing.expect(try cacheFileExists(alloc, &temp, id));

    // Rewrite a middle log line in place, preserving total length and the
    // final line: the watermark cannot see it, and this test pins that a
    // verified cache serves its own content for the covered prefix.
    {
        const sessions = try profile_paths.sessionsDir(alloc, temp.home);
        defer alloc.free(sessions);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, id, "events.jsonl" });
        defer alloc.free(path);
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_write });
        defer file.close(io_mod.getIo());
        const len = try file.length(io_mod.getIo());
        const bytes = try alloc.alloc(u8, @intCast(len));
        defer alloc.free(bytes);
        _ = try file.readPositionalAll(io_mod.getIo(), bytes, 0);
        const at = std.mem.find(u8, bytes, "first question").?;
        @memcpy(bytes[at..][0.."first question".len], "first qu3stion");
        try file.writePositionalAll(io_mod.getIo(), bytes, 0);
    }

    var second = try temp.root.resumeForWrite(alloc, id, .{});
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings("first question", second.state.history[0].assistant.user.text);
}

test "history snapshot tolerates torn cache tails and spliced log growth" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    const id = "snapshot-torn-and-grown";
    try buildTwoTurnSession(alloc, &temp, id);

    var first = try temp.root.resumeForWrite(alloc, id, .{});
    const baseline = try dupeHistory(alloc, first.state.history);
    defer session.freeHistoryTurnSlice(alloc, baseline);
    first.deinit(alloc);
    try std.testing.expect(try cacheFileExists(alloc, &temp, id));

    // Tear the cache tail mid-frame: the valid prefix shortens and the resume
    // splices the uncovered log suffix.
    {
        const sessions = try profile_paths.sessionsDir(alloc, temp.home);
        defer alloc.free(sessions);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, id, history_snapshot.file_name });
        defer alloc.free(path);
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_write });
        defer file.close(io_mod.getIo());
        const len = try file.length(io_mod.getIo());
        try file.setLength(io_mod.getIo(), len - 3);
    }
    var torn = try temp.root.resumeForWrite(alloc, id, .{});
    const torn_history = try dupeHistory(alloc, torn.state.history);
    defer session.freeHistoryTurnSlice(alloc, torn_history);
    torn.deinit(alloc);
    try expectSameHistory(baseline, torn_history);

    // A third turn committed through the live session lands only in the log
    // (nothing mirrors at commit time); the next resume replays it as a log
    // suffix over the cached prefix and re-tees the cache forward.
    {
        var loaded = try temp.root.resumeForWrite(alloc, id, .{});
        var initial = try testState(alloc, id, 40);
        defer initial.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = initial.conversation_language,
            .total_input_tokens = 5,
            .total_output_tokens = 6,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("third question") },
                .assistant = @constCast("third answer"),
            } },
        } }, 50);
        loaded.deinit(alloc);
    }
    var rebuilt = try temp.root.resumeForWrite(alloc, id, .{});
    const rebuilt_history = try dupeHistory(alloc, rebuilt.state.history);
    defer session.freeHistoryTurnSlice(alloc, rebuilt_history);
    rebuilt.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), rebuilt_history.len);
    try expectSameHistory(baseline, rebuilt_history[0..2]);
    try std.testing.expectEqualStrings("third question", rebuilt_history[2].assistant.user.text);

    // Corrupt the last cache frame's payload: CRC mismatch shortens the
    // prefix, the log suffix covers the rest.
    {
        const sessions = try profile_paths.sessionsDir(alloc, temp.home);
        defer alloc.free(sessions);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ sessions, id, history_snapshot.file_name });
        defer alloc.free(path);
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_write });
        defer file.close(io_mod.getIo());
        const len = try file.length(io_mod.getIo());
        try file.writePositionalAll(io_mod.getIo(), "Z", len - 2);
    }
    var grown = try temp.root.resumeForWrite(alloc, id, .{});
    defer grown.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), grown.state.history.len);
    try std.testing.expectEqualStrings("third question", grown.state.history[2].assistant.user.text);
}

test "history snapshot replays compacted sessions identically" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    const id = "snapshot-compacted";
    var initial = try testState(alloc, id, 10);
    defer initial.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = initial.conversation_language,
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("old question") },
                .assistant = @constCast("old answer"),
            } },
        } }, 20);
        _ = try loaded.commitContextCompaction(alloc, .{
            .summary = @constCast("<context_handoff>earlier work summarized</context_handoff>"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        }, null, null, 30);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = initial.conversation_language,
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("new question") },
                .assistant = @constCast("new answer"),
            } },
        } }, 40);
    }
    var first = try temp.root.resumeForWrite(alloc, id, .{});
    const uncached = try dupeHistory(alloc, first.state.history);
    defer session.freeHistoryTurnSlice(alloc, uncached);
    first.deinit(alloc);
    try std.testing.expect(try cacheFileExists(alloc, &temp, id));

    var second = try temp.root.resumeForWrite(alloc, id, .{});
    defer second.deinit(alloc);
    try expectSameHistory(uncached, second.state.history);
    try std.testing.expect(second.state.history[0] == .compacted_summary);
}

test "mid-turn checkpoint resumes only its suffix while preserving archived tool execution" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |finish_turn| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "conversation-active-checkpoint", 10);
        defer initial.deinit(alloc);
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            for ([_][]const u8{ "first-summarized-call", "second-summarized-call" }, 0..) |call_id, index| {
                var calls = [_]types.ToolCall{.{ .id = call_id, .name = "command", .arguments_json = "{}" }};
                var results = [_]types.PersistedToolResult{.{
                    .tool_call_id = @constCast(call_id),
                    .tool_name = @constCast("command"),
                    .status = .success,
                    .output = @constCast("summarized output"),
                    .output_handle = @constCast("saved-result.log"),
                    .output_bytes = 16,
                    .stored_output_bytes = 16,
                }};
                var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
                _ = try loaded.commitContextCompaction(alloc, .{
                    .summary = @constCast("<context_handoff>prior work completed</context_handoff>"),
                    .removed_turn_count = 0,
                    .compaction_count = index + 1,
                }, .{
                    .user = .{ .text = @constCast("complete the request") },
                    .assistant = @constCast(""),
                    .execution = .{ .tool_steps = &steps },
                }, null, 20);
            }
            if (finish_turn) {
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = initial.conversation_language,
                    .total_input_tokens = 0,
                    .total_output_tokens = 0,
                    .turn = .{ .assistant = .{
                        .user = .{ .text = @constCast("complete the request") },
                        .assistant = @constCast("remaining answer"),
                    } },
                } }, 30);
            } else {
                const writer = &loaded.conversation_writer;
                const partial_suffix = try session_event.encodeConversationFrame(alloc, .{
                    .seq = writer.last_seq + 1,
                    .timestamp_ms = 30,
                    .event = .{ .assistant = .{ .text = "unfinished suffix" } },
                });
                defer alloc.free(partial_suffix);
                try writer.file.writePositionalAll(std.testing.io, partial_suffix, writer.committed_bytes);
                try writer.file.writePositionalAll(std.testing.io, "{\"schema_version\":1", writer.committed_bytes + partial_suffix.len);
            }
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), resumed.state.history.len);
        try std.testing.expect(resumed.state.history[0] == .compacted_summary);
        const title = (try resumed.conversationTitle(alloc)).?;
        defer alloc.free(title);
        try std.testing.expectEqualStrings("complete the request", title);
        const suffix = resumed.state.history[1];
        if (finish_turn) {
            try std.testing.expectEqualStrings("remaining answer", suffix.assistant.assistant);
            try std.testing.expectEqual(@as(usize, 0), suffix.assistant.execution.tool_steps.len);
        } else {
            try std.testing.expect(suffix == .interrupted);
            try std.testing.expectEqual(@as(usize, 0), suffix.interrupted.execution.tool_steps.len);
        }
        const archive = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, archive);
        try std.testing.expectEqual(@as(usize, 1), archive.len);
        const archived_execution = switch (archive[0]) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 2), archived_execution.tool_steps.len);
        try std.testing.expectEqualStrings("first-summarized-call", archived_execution.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings("second-summarized-call", archived_execution.tool_steps[1].tool_calls[0].id);
        const full_archive = try loadConversationArchive(alloc, &resumed.log.dir);
        defer session.freeHistoryTurnSlice(alloc, full_archive);
        var raw_turns: usize = 0;
        for (full_archive) |turn| {
            if (turn != .compacted_summary) raw_turns += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), raw_turns);
        const bytes = try resumed.conversation_writer.readAllForTest(alloc);
        defer alloc.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"user\":{"));
    }
}

test "retained context checkpoint survives restart and appends each execution once" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |repeat| {
        for ([_]bool{ false, true }) |finish| {
            var temp = try TempRoot.init(alloc);
            defer temp.deinit(alloc);
            var initial = try testState(alloc, "retained-context-checkpoint", 10);
            defer initial.deinit(alloc);
            const ids = [_][]const u8{ "older-call", "recent-call", "newest-call", "final-call" };
            var calls: [4][1]types.ToolCall = undefined;
            var results: [4][1]types.PersistedToolResult = undefined;
            var steps: [4]types.ToolExecutionStep = undefined;
            for (ids, 0..) |id, index| {
                calls[index] = .{.{ .id = id, .name = "shell", .arguments_json = "{\"command\":\"printf evidence\"}" }};
                results[index] = .{.{
                    .tool_call_id = @constCast(id),
                    .tool_name = @constCast("shell"),
                    .status = .success,
                    .output = @constCast("exact observed bytes\n"),
                    .output_handle = @constCast(id),
                    .preview = @constCast("exact observed bytes\n"),
                    .output_bytes = 21,
                    .stored_output_bytes = 21,
                }};
                steps[index] = .{ .tool_calls = &calls[index], .tool_results = &results[index] };
            }
            const user = types.UserTurn{ .text = @constCast("continue this work") };
            {
                var loaded = try temp.root.startConversationSession(alloc, initial, .{});
                defer loaded.deinit(alloc);
                _ = try loaded.commitContextCompaction(alloc, .{
                    .summary = @constCast("<context_handoff>Older evidence.</context_handoff>"),
                    .removed_turn_count = 0,
                    .compaction_count = 1,
                }, .{ .user = user, .assistant = @constCast(""), .execution = .{ .tool_steps = steps[0..2] } }, .{ .tool_steps = 1 }, 20);
                if (repeat) {
                    _ = try loaded.commitContextCompaction(alloc, .{
                        .summary = @constCast("<context_handoff>Updated older evidence.</context_handoff>"),
                        .removed_turn_count = 0,
                        .compaction_count = 2,
                    }, .{ .user = user, .assistant = @constCast(""), .execution = .{ .tool_steps = steps[1..3] } }, .{ .tool_steps = 1 }, 30);
                }
                if (finish) {
                    const first: usize = if (repeat) 2 else 1;
                    _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                        .conversation_language = initial.conversation_language,
                        .total_input_tokens = 0,
                        .total_output_tokens = 0,
                        .turn = .{ .assistant = .{
                            .user = user,
                            .assistant = @constCast("done"),
                            .execution = .{ .tool_steps = steps[first .. first + 2] },
                        } },
                    } }, 40);
                }
            }
            var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
            defer resumed.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 2), resumed.state.history.len);
            try std.testing.expect(resumed.state.history[0] == .compacted_summary);
            const entry = resumed.state.history[1];
            const execution = switch (entry) {
                .assistant => |turn| turn.execution,
                .interrupted => |turn| turn.execution,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, if (finish) 2 else 1), execution.tool_steps.len);
            try std.testing.expectEqualStrings(ids[if (repeat) @as(usize, 2) else 1], execution.tool_steps[0].tool_calls[0].id);
            const archive = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
            defer session.freeHistoryTurnSlice(alloc, archive);
            const archived = switch (archive[0]) {
                .assistant => |turn| turn.execution,
                .interrupted => |turn| turn.execution,
                else => return error.TestUnexpectedResult,
            };
            const count: usize = 2 + @as(usize, @intFromBool(repeat)) + @as(usize, @intFromBool(finish));
            try std.testing.expectEqual(count, archived.tool_steps.len);
            for (archived.tool_steps, 0..) |step, index| {
                try std.testing.expectEqualStrings(ids[index], step.tool_calls[0].id);
                try std.testing.expectEqualStrings("exact observed bytes\n", step.tool_results[0].preview.?);
            }
        }
    }
}

test "mid-turn checkpoint retains a bound recovery suffix across writable resume" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-checkpoint-recovery", 10);
    defer initial.deinit(alloc);
    const user = types.UserTurn{
        .text = @constCast("finish the request"),
        .work_id = @constCast("exact-open-work"),
    };
    var recovery_before: ?[]u8 = null;
    defer if (recovery_before) |bytes| alloc.free(bytes);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.commitContextCompaction(alloc, .{
            .summary = @constCast("<context_handoff>prior work completed</context_handoff>"),
            .removed_turn_count = 0,
            .compaction_count = 1,
        }, .{ .user = user, .assistant = @constCast("") }, null, 20);
        _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = .{
            .turn_id = 7,
            .user = .{ .text = user.text },
            .assistant_source = @constCast("remaining draft"),
            .cause = .network_interrupted,
            .action = .retrying_request,
            .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 1,
        } } }, 30);
        recovery_before = try readManagedFileAlloc(alloc, &loaded.log.dir, recovery_checkpoint_file, session_codec.max_recovery_checkpoint_bytes);
    }
    {
        var readonly = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer readonly.deinit(alloc);
        try std.testing.expectEqualStrings("exact-open-work", readonly.recovery_checkpoint.?.user.work_id orelse return error.MissingRecoveryWorkId);
    }
    {
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expect(resumed.conversation_writer.turn_open);
        try std.testing.expectEqual(@as(usize, 1), resumed.state.history.len);
        try std.testing.expectEqualStrings("remaining draft", resumed.state.recovery_checkpoint.?.assistant_source);
        try std.testing.expectEqualStrings("exact-open-work", resumed.state.recovery_checkpoint.?.user.work_id orelse return error.MissingRecoveryWorkId);
        const recovery_after = try readManagedFileAlloc(alloc, &resumed.log.dir, recovery_checkpoint_file, session_codec.max_recovery_checkpoint_bytes);
        defer alloc.free(recovery_after);
        try std.testing.expectEqualStrings(recovery_before.?, recovery_after);
        _ = try resumed.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = initial.conversation_language,
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{ .user = user, .assistant = @constCast("remaining answer") } },
        } }, 40);
    }
    var completed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer completed.deinit(alloc);
    try std.testing.expect(!completed.conversation_writer.turn_open);
    try std.testing.expectEqual(@as(usize, 2), completed.state.history.len);
    try std.testing.expect(completed.state.recovery_checkpoint == null);
    try std.testing.expectEqualStrings("remaining answer", completed.state.history[1].assistant.assistant);
}

test "recovery cleanup failure does not reject a durable conversation append" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-cleanup", 10);
    defer initial.deinit(alloc);
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 7,
        .user = .{ .text = @constCast("continue the request") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    _ = try loaded.appendEvent(alloc, .{
        .recovery_checkpoint_set = .{ .checkpoint = checkpoint },
    }, 20);
    try loaded.log.dir.dir.deleteFile(std.testing.io, recovery_checkpoint_file);
    try loaded.log.dir.dir.createDir(std.testing.io, recovery_checkpoint_file, private_dir_permissions);
    const position = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = initial.conversation_language,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .turn = .{ .assistant = .{
            .user = checkpoint.user,
            .assistant = @constCast("finished answer"),
        } },
    } }, 30);
    try std.testing.expectEqual(@as(u64, 3), position.through_seq);
    try std.testing.expectEqual(@as(?session_codec.RecoveryCheckpoint, null), loaded.state.recovery_checkpoint);
}

test "cache-free permission state resumes from its domain file" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-permission", 10);
    defer initial.deinit(alloc);
    const key = try session_permission_state.RuleKey.init(
        .command,
        "command\x00/workspace\x00zig build",
    );
    var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{
        .key = key,
        .display_identity = "zig build",
        .decision = .deny,
        .expected_generation = null,
    } });
    var permissions = applied.takeApplied() orelse return error.TestUnexpectedResult;
    defer permissions.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        try loaded.replacePermissionState(
            alloc,
            permissions,
            20,
        );
    }

    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(resumed.permission_state, key),
    );
}

test "review feedback survives conversation resume range and archive replay" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |review_feedback| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "review-feedback-resume", 10);
        defer initial.deinit(alloc);
        var calls = [_]types.ToolCall{.{
            .id = "call-review",
            .name = "shell",
            .arguments_json = "{}",
        }};
        var results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("call-review"),
            .tool_name = @constCast("shell"),
            .status = .failure,
            .output = @constCast("Security review held this action."),
            .output_handle = @constCast("review-feedback.txt"),
            .output_bytes = "Security review held this action.".len,
            .stored_output_bytes = "Security review held this action.".len,
            .review_feedback = review_feedback,
        }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            const session_path = try io_mod.dirRealpathAlloc(alloc, loaded.log.dir.dir, ".");
            defer alloc.free(session_path);
            var capability = try session_child_store.SessionChildCapability.init(alloc, loaded.log.dir.dir, session_path, .writable);
            defer capability.deinit();
            var artifact = try capability.atomicReplace(alloc, .tool_results, "review-feedback.txt", "Security review held this action.");
            defer artifact.deinit(alloc);
            _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 1,
                .total_output_tokens = 1,
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("Check the result.") },
                    .assistant = @constCast("I will inspect another path."),
                    .execution = .{ .tool_steps = &steps },
                } },
            } }, 20);
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const range = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, range);
        const archive = try loadConversationArchive(alloc, &resumed.log.dir);
        defer session.freeHistoryTurnSlice(alloc, archive);
        var readonly = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer readonly.deinit(alloc);
        for ([_][]const types.HistoryTurn{ resumed.state.history, range, archive, readonly.history }) |history| {
            try std.testing.expectEqual(@as(usize, 1), history.len);
            const turn = history[0].assistant;
            try std.testing.expectEqualStrings("Check the result.", turn.user.text);
            try std.testing.expectEqualStrings("I will inspect another path.", turn.assistant);
            const result = turn.execution.tool_steps[0].tool_results[0];
            try std.testing.expectEqual(review_feedback, result.review_feedback);
            try std.testing.expectEqualStrings("Security review held this action.", result.output);
            try std.testing.expectEqual(types.PersistedToolStatus.failure, result.status);
        }
    }
}

test "steering delivery and continuation survive conversation resume range and archive" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for (std.enums.values(types.SteeringDeliveryForm)) |delivery| {
        for ([_]bool{ false, true }) |continuation| {
            var temp = try TempRoot.init(alloc);
            defer temp.deinit(alloc);
            var initial = try testState(alloc, "steering-delivery-resume", 10);
            defer initial.deinit(alloc);
            var steering = [_]types.PersistedSteering{.{
                .text = @constCast("raw update"),
                .assistant_prefix = @constCast("partial answer"),
                .after_tool_step_count = 0,
                .delivery = delivery,
            }};
            const user: types.UserTurn = .{ .text = @constCast("raw prompt"), .continuation = continuation };
            {
                var loaded = try temp.root.startConversationSession(alloc, initial, .{});
                defer loaded.deinit(alloc);
                for ([_]types.HistoryTurn{
                    .{ .assistant = .{ .user = user, .assistant = @constCast("answer"), .execution = .{ .steering = &steering } } },
                    .{ .interrupted = .{ .user = user, .assistant = @constCast("partial final"), .execution = .{ .steering = &steering } } },
                }) |turn| {
                    _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                        .conversation_language = .literal("en"),
                        .total_input_tokens = 1,
                        .total_output_tokens = 1,
                        .turn = turn,
                    } }, 20);
                }
            }
            var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
            defer resumed.deinit(alloc);
            const range = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 2);
            defer session.freeHistoryTurnSlice(alloc, range);
            const archive = try loadConversationArchive(alloc, &resumed.log.dir);
            defer session.freeHistoryTurnSlice(alloc, archive);
            var readonly = try temp.root.loadReadOnly(alloc, initial.id, .{});
            defer readonly.deinit(alloc);
            for ([_][]const types.HistoryTurn{ resumed.state.history, range, archive, readonly.history }) |history| {
                try std.testing.expectEqual(@as(usize, 2), history.len);
                for (history) |turn| {
                    const restored_user = switch (turn) {
                        .assistant => |value| value.user,
                        .interrupted => |value| value.user,
                        else => unreachable,
                    };
                    const execution = switch (turn) {
                        .assistant => |value| value.execution,
                        .interrupted => |value| value.execution,
                        else => unreachable,
                    };
                    try std.testing.expectEqual(continuation, restored_user.continuation);
                    try std.testing.expectEqualStrings("raw prompt", restored_user.text);
                    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
                    try std.testing.expectEqual(delivery, execution.steering[0].delivery);
                    try std.testing.expectEqualStrings("raw update", execution.steering[0].text);
                    try std.testing.expectEqualStrings("partial answer", execution.steering[0].assistant_prefix.?);
                    try std.testing.expect(!execution.steering[0].root_user_authority);
                }
            }
        }
    }
}

test "conversation readers take marked event times from the frame and leave unmarked times unknown" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{ .read = true });
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    for ([_]bool{ true, false }) |known| {
        const marker: ?i64 = if (known) 999 else null;
        _ = try writer.append(alloc, 10, .{ .user = .{ .text = "request" } });
        _ = try writer.append(alloc, 101, .{ .assistant = .{ .text = "tool step", .created_at_ms = marker } });
        _ = try writer.append(alloc, 102, .{ .tool_call = .{ .call_id = "read", .tool_name = "read_file", .arguments_json = "{}", .created_at_ms = marker } });
        _ = try writer.append(alloc, 103, .{ .tool_result = .{ .call_id = "read", .tool_name = "read_file", .status = .success, .artifact_ref = "result.txt", .stored_bytes = 4, .completeness = .complete, .preview = "done" } });
        _ = try writer.append(alloc, 202, .{ .assistant = .{ .text = "prefix", .created_at_ms = marker } });
        _ = try writer.append(alloc, 303, .{ .steering = .{ .text = "model reminder", .created_at_ms = marker, .host_reminder = .{ .kind = .continuation, .id = "notice" }, .host_reminder_notice = "published notice" } });
        _ = try writer.append(alloc, 404, .{ .assistant = .{ .text = "answer", .created_at_ms = marker } });
        _ = try writer.append(alloc, 405, .{ .turn_completed = .{} });
    }
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const archive = try loadConversationArchive(alloc, &dir);
    defer session.freeHistoryTurnSlice(alloc, archive);
    var buffer: [4096]u8 = undefined;
    var reader = try ConversationHistoryReader.init(alloc, &dir, &buffer);
    defer reader.deinit();
    for (archive, 0..) |saved, index| {
        const streamed = (try reader.next()).?;
        defer types.freeHistoryTurn(alloc, streamed);
        for ([_]types.HistoryTurn{ saved, streamed }) |turn| {
            const execution = turn.assistant.execution;
            const known = index == 0;
            try std.testing.expectEqual(@as(?i64, if (known) 404 else null), turn.assistant.assistant_created_at_ms);
            try std.testing.expectEqual(@as(?i64, if (known) 101 else null), execution.tool_steps[0].assistant_created_at_ms);
            try std.testing.expectEqual(@as(?i64, if (known) 102 else null), execution.tool_steps[0].created_at_ms);
            try std.testing.expectEqual(@as(?i64, if (known) 202 else null), execution.steering[0].assistant_prefix_created_at_ms);
            try std.testing.expectEqual(@as(?i64, if (known) 303 else null), execution.steering[0].created_at_ms);
            try std.testing.expectEqualStrings("published notice", execution.steering[0].host_reminder_notice.?);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), archive.len);
    try std.testing.expect((try reader.next()) == null);
}

test "event timestamp provenance and published notices survive every conversation reader" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |known| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "event-provenance", 10);
        defer initial.deinit(alloc);
        var steps = [_]types.ToolExecutionStep{.{
            .assistant = @constCast("first step"),
            .created_at_ms = if (known) 101 else null,
            .assistant_created_at_ms = if (known) 101 else null,
        }};
        var steering = [_]types.PersistedSteering{.{
            .text = @constCast("model-only reminder"),
            .created_at_ms = if (known) 303 else null,
            .assistant_prefix = @constCast("prefix"),
            .assistant_prefix_created_at_ms = if (known) 202 else null,
            .after_tool_step_count = 1,
            .host_reminder = .{ .kind = .continuation, .id = "continuation:1:1" },
            .host_reminder_notice = "Continuing: published notice",
        }};
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            for ([_]types.HistoryTurn{
                .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("answer"), .assistant_created_at_ms = if (known) 404 else null, .execution = .{ .tool_steps = &steps, .steering = &steering } } },
                .{ .interrupted = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("partial"), .assistant_created_at_ms = if (known) 404 else null, .execution = .{ .tool_steps = &steps, .steering = &steering } } },
            }) |turn| {
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = .literal("en"),
                    .total_input_tokens = 1,
                    .total_output_tokens = 1,
                    .turn = turn,
                } }, 999);
            }
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const range = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 2);
        defer session.freeHistoryTurnSlice(alloc, range);
        const archive = try loadConversationArchive(alloc, &resumed.log.dir);
        defer session.freeHistoryTurnSlice(alloc, archive);
        var readonly = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer readonly.deinit(alloc);
        for ([_][]const types.HistoryTurn{ resumed.state.history, range, archive, readonly.history }) |history| {
            try std.testing.expectEqual(@as(usize, 2), history.len);
            for (history) |turn| {
                const assistant_created_at_ms = switch (turn) {
                    .assistant => |value| value.assistant_created_at_ms,
                    .interrupted => |value| value.assistant_created_at_ms,
                    else => unreachable,
                };
                try std.testing.expectEqual(@as(?i64, if (known) 404 else null), assistant_created_at_ms);
                const execution = switch (turn) {
                    .assistant => |value| value.execution,
                    .interrupted => |value| value.execution,
                    else => unreachable,
                };
                try std.testing.expectEqual(steps[0].created_at_ms, execution.tool_steps[0].created_at_ms);
                try std.testing.expectEqual(steps[0].assistant_created_at_ms, execution.tool_steps[0].assistant_created_at_ms);
                try std.testing.expectEqual(steering[0].created_at_ms, execution.steering[0].created_at_ms);
                try std.testing.expectEqual(steering[0].assistant_prefix_created_at_ms, execution.steering[0].assistant_prefix_created_at_ms);
                try std.testing.expectEqualStrings("Continuing: published notice", execution.steering[0].host_reminder_notice.?);
            }
        }
    }
}

test "cache-free resume rebuilds tool calls and external result references" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const provider_state = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"kept\"}]" };
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-tool-resume", 10);
    defer initial.deinit(alloc);
    var calls = [_]types.ToolCall{.{
        .id = "call-shell",
        .name = "shell",
        .arguments_json = "{\"command\":\"printf done\"}",
        .provider_result = "{\"native\":true}",
        .provenance = .provider_executed,
    }};
    var feedback = [_][]u8{@constCast("inspect the result")};
    const presentation_lines = [_]types.CommittedFilePresentationLine{.{
        .kind = .addition,
        .new_line = 1,
        .text = "done",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-shell"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("done"),
        .output_handle = @constCast("result-shell.txt"),
        .output_bytes = 9,
        .stored_output_bytes = 4,
        .truncated = true,
        .provider_native = true,
        .created_at_ms = 19,
        .permission_feedback = &feedback,
        .committed_file_presentation = .{
            .path = "done.txt",
            .kind = .added,
            .lines = &presentation_lines,
            .additions = 1,
            .deletions = 0,
            .truncated = false,
            .after_content = "done\n",
            .lifecycle_id = .{ .turn_id = 7, .call_id = "call-shell" },
        },
        .command_output_replay = .{ .available = .{
            .handle = @constCast("reirin-command-replay-test.bin"),
            .framed_bytes = 42,
        } },
        .command_process_presentation = .{ .exit_code = 7 },
        .terminal_action_presentation = .{ .returned = .{ .exited = 7 } },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Running it."),
        .created_at_ms = 15,
        .assistant_created_at_ms = 14,
        .provider_replay = provider_state,
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    var files = [_]types.FileEvidence{.{
        .path = @constCast("done.txt"),
        .tool_call_id = @constCast("call-shell"),
        .tool_name = @constCast("shell"),
        .action = .write,
        .model_view_covers_full_file = true,
    }};
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("Run it.") },
                .provider_replay = provider_state,
                .assistant = @constCast("Done."),
                .execution = .{
                    .tool_steps = &steps,
                    .files = &files,
                    .turn_summary = .{
                        .started_at_ms = 10,
                        .completed_at_ms = 20,
                        .turn_duration_ms = 10,
                    },
                },
            } },
        } }, 20);
    }

    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), resumed.history.len);
    const execution = resumed.history[0].assistant.execution;
    try std.testing.expectEqual(@as(?i64, 15), execution.tool_steps[0].created_at_ms);
    try std.testing.expectEqual(@as(?i64, 14), execution.tool_steps[0].assistant_created_at_ms);
    try std.testing.expectEqualStrings(provider_state.parts_json, resumed.history[0].assistant.provider_replay.?.parts_json);
    try std.testing.expectEqualStrings(provider_state.parts_json, execution.tool_steps[0].provider_replay.?.parts_json);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqualStrings("call-shell", execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqual(
        types.ToolExecutionProvenance.provider_executed,
        execution.tool_steps[0].tool_calls[0].provenance,
    );
    try std.testing.expectEqualStrings(
        "{\"native\":true}",
        execution.tool_steps[0].tool_calls[0].provider_result.?,
    );
    try std.testing.expectEqualStrings(
        "result-shell.txt",
        execution.tool_steps[0].tool_results[0].output_handle.?,
    );
    try std.testing.expectEqualStrings(
        "inspect the result",
        execution.tool_steps[0].tool_results[0].permission_feedback[0],
    );
    const result = execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 9), result.output_bytes);
    try std.testing.expectEqual(@as(usize, 4), result.stored_output_bytes);
    try std.testing.expect(result.truncated);
    try std.testing.expect(result.provider_native);
    try std.testing.expectEqual(@as(i64, 19), result.created_at_ms);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        result.command_process_presentation.?,
    );
    try std.testing.expectEqual(
        types.TerminalActionPresentation{ .returned = .{ .exited = 7 } },
        result.terminal_action_presentation.?,
    );
    const presentation = result.committed_file_presentation.?;
    try std.testing.expectEqualStrings("done.txt", presentation.path);
    try std.testing.expectEqualStrings("done\n", presentation.after_content.?);
    try std.testing.expectEqual(@as(u64, 7), presentation.lifecycle_id.?.turn_id);
    try std.testing.expectEqual(@as(usize, 1), execution.files.len);
    try std.testing.expectEqualStrings("done.txt", execution.files[0].path);
    try std.testing.expect(execution.files[0].model_view_covers_full_file);
    try std.testing.expectEqual(@as(u64, 10), execution.turn_summary.?.turn_duration_ms);
    const replay = execution.tool_steps[0].tool_results[0].command_output_replay orelse
        return error.TestExpectedCommandReplay;
    switch (replay) {
        .available => |descriptor| {
            try std.testing.expectEqualStrings(
                "reirin-command-replay-test.bin",
                descriptor.handle,
            );
            try std.testing.expectEqual(@as(usize, 42), descriptor.framed_bytes);
        },
        .unavailable => return error.TestExpectedCommandReplay,
    }
}

test "native computer metadata survives session resume range archive and cache replay" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const raw_json = " { \"call_id\": \"native/call:1\", \"action\": \"screenshot\" }\n";
    const checks = " [ { \"id\": \"check_1\", \"code\": \"sensitive\" } ] ";
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    for (std.meta.tags(types.NativeComputerKind)) |kind| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "native-computer-resume", 10);
        defer initial.deinit(alloc);
        var calls = [_]types.ToolCall{.{ .id = "native/call:1", .name = "computer", .arguments_json = "{\"action\":\"screenshot\"}", .native = .{ .kind = kind, .raw_json = raw_json } }};
        var images = [_]types.ToolImage{.{ .data = @constCast(png), .mime_type = @constCast("image/png"), .machine = @constCast("buildbox") }};
        var results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("native/call:1"),
            .tool_name = @constCast("computer"),
            .status = .success,
            .output = @constCast("snapshot 1"),
            .output_bytes = "snapshot 1".len,
            .stored_output_bytes = "snapshot 1".len,
            .tool_images = &images,
            .native = .{ .kind = kind, .acknowledged_safety_checks_json = checks },
        }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            // Root is the low-level constructor; Store normally attaches this
            // managed-child capability before product commit preparation.
            const session_path = try io_mod.dirRealpathAlloc(alloc, loaded.log.dir.dir, ".");
            defer alloc.free(session_path);
            const capability = try alloc.create(session_child_store.SessionChildCapability);
            capability.* = session_child_store.SessionChildCapability.init(
                alloc,
                loaded.log.dir.dir,
                session_path,
                .writable,
            ) catch |err| {
                alloc.destroy(capability);
                return err;
            };
            loaded.child_capability = capability;
            // Product commit callers prepare an owned turn so inline results
            // become session artifacts before the conversation frames append.
            var prepared = try types.dupeHistoryTurn(alloc, .{ .assistant = .{
                .user = .{ .text = @constCast("Observe the active machine.") },
                .assistant = @constCast("Observed."),
                .execution = .{ .tool_steps = &steps },
            } });
            defer types.freeHistoryTurn(alloc, prepared);
            try loaded.prepareHistoryTurnForCommit(alloc, &prepared);
            _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 1,
                .total_output_tokens = 1,
                .turn = prepared,
            } }, 20);
        }
        var uncached = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer uncached.deinit(alloc);
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        const range = try loadConversationHistoryRange(alloc, &resumed.log.dir, 0, 1);
        defer session.freeHistoryTurnSlice(alloc, range);
        const archive = try loadConversationArchive(alloc, &resumed.log.dir);
        defer session.freeHistoryTurnSlice(alloc, archive);
        var cached = try temp.root.loadReadOnly(alloc, initial.id, .{});
        defer cached.deinit(alloc);
        for ([_][]const types.HistoryTurn{ uncached.history, resumed.state.history, range, archive, cached.history }) |history| {
            const execution = history[0].assistant.execution;
            const call = execution.tool_steps[0].tool_calls[0];
            const result = execution.tool_steps[0].tool_results[0];
            try std.testing.expectEqualStrings("native/call:1", call.id);
            try std.testing.expectEqualStrings(call.id, result.tool_call_id);
            try std.testing.expectEqual(types.ToolExecutionProvenance.reirin_local, call.provenance);
            try std.testing.expect(!result.provider_native);
            try std.testing.expectEqual(kind, call.native.?.kind);
            try std.testing.expectEqualStrings(raw_json, call.native.?.raw_json);
            try std.testing.expectEqual(kind, result.native.?.kind);
            try std.testing.expectEqualStrings(checks, result.native.?.acknowledged_safety_checks_json.?);
            var messages: std.ArrayList(types.ChatMessage) = .empty;
            defer messages.deinit(alloc);
            try session.appendExecutionMemoryChatMessages(alloc, &messages, execution);
            try std.testing.expectEqualStrings(raw_json, messages.items[0].tool_calls[0].native.?.raw_json);
            try std.testing.expectEqualStrings(checks, messages.items[1].tool_result_memory.?.native.?.acknowledged_safety_checks_json.?);
            const path = try io_mod.dirRealpathAlloc(alloc, resumed.log.dir.dir, ".");
            defer alloc.free(path);
            var capability = try session_child_store.SessionChildCapability.init(alloc, resumed.log.dir.dir, path, .writable);
            defer capability.deinit();
            const restored_images = try result_store.loadToolImages(alloc, &capability, result.tool_image_handle.?);
            defer types.freeToolImages(alloc, restored_images);
            try std.testing.expectEqual(@as(usize, 1), restored_images.len);
            try std.testing.expectEqualStrings(png, restored_images[0].data);
            try std.testing.expectEqualStrings("buildbox", restored_images[0].machine.?);
        }
    }
}

const SkillReplayArtifact = enum { intact, missing, mismatched };

fn checkCompleteSkillReplayArtifact(artifact: SkillReplayArtifact) !void {
    const alloc = std.testing.allocator;
    const runtime_memory = @import("../agent/runtime/execution_memory.zig");
    const execution_memory = @import("../agent/execution_memory.zig");
    const full_output = "<skill_content name=\"workflow\" location=\"/skills/workflow\" resource=\"SKILL.md\" complete=\"true\">\n" ++
        ("required instruction\n" ** 1200) ++ "COMPLETE_SKILL_TAIL\n</skill_content>";
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "complete-skill-replay", 10);
    defer initial.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var calls = [_]types.ToolCall{.{ .id = "load-skill", .name = "skill", .arguments_json = "{\"location\":\"/skills/workflow\"}" }};
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        const session_path = try io_mod.dirRealpathAlloc(alloc, loaded.log.dir.dir, ".");
        defer mem_utils.free(alloc, session_path);
        var capability = try session_child_store.SessionChildCapability.init(alloc, loaded.log.dir.dir, session_path, .writable);
        defer capability.deinit();
        const prepared = try runtime_memory.prepareToolExecutionOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .session_child_capability = &capability,
        }, calls[0], .{ .status = .success, .model_content_kind = .complete_skill, .model_output = full_output }, null);
        try std.testing.expect(full_output.len > result_store.large_result_threshold_bytes);
        try std.testing.expect(!prepared.memory.truncated);
        try std.testing.expectEqualStrings(full_output, prepared.model_output);
        var results = [_]types.PersistedToolResult{try execution_memory.makePersistedToolResult(
            alloc,
            calls[0].id,
            calls[0].name,
            .success,
            prepared.model_output,
            prepared.memory,
        )};
        defer freeConversationToolResult(alloc, results[0]);
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("Use this skill.") },
                .assistant = @constCast("Loaded the instructions."),
                .execution = .{ .tool_steps = &steps },
            } },
        } }, 20);
        const handle = prepared.memory.output_handle.?;
        switch (artifact) {
            .intact => {},
            .missing => try capability.delete(.tool_results, handle),
            .mismatched => {
                var replacement = try capability.atomicReplace(alloc, .tool_results, handle, "different-sized content");
                replacement.deinit(alloc);
            },
        }
    }
    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    const execution = resumed.history[0].assistant.execution;
    const replayed = execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(types.PersistedToolStatus.success, replayed.status);
    try std.testing.expectEqual(full_output.len, replayed.stored_output_bytes);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try session.appendExecutionMemoryChatMessages(arena, &messages, execution);
    const projected = messages.items[1].content.?;
    if (artifact == .intact) {
        try std.testing.expect(!replayed.truncated);
        try std.testing.expectEqualStrings(full_output, projected);
    } else {
        try std.testing.expect(replayed.truncated);
        try std.testing.expect(std.mem.find(u8, projected, "unavailable") != null);
        try std.testing.expect(std.mem.find(u8, projected, "complete=\"true\"") == null);
        try std.testing.expect(std.mem.find(u8, projected, "required instruction") == null);
    }
}

test "complete skill replay distinguishes intact missing and mismatched artifacts" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for (std.enums.values(SkillReplayArtifact)) |artifact| {
        try checkCompleteSkillReplayArtifact(artifact);
    }
}

test "cache-free resume loads only the latest checkpoint and suffix" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-checkpoint", 10);
    defer initial.deinit(alloc);
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("old question") },
                .assistant = @constCast("old answer"),
            } },
        } }, 20);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 2,
            .total_output_tokens = 2,
            .turn = .{ .compacted_summary = .{
                .summary = @constCast("<context_handoff>summary</context_handoff>"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            } },
        } }, 30);
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 3,
            .total_output_tokens = 3,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("new question") },
                .assistant = @constCast("new answer"),
            } },
        } }, 40);
    }

    var resumed = try temp.root.loadReadOnly(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), resumed.history.len);
    try std.testing.expect(resumed.history[0] == .compacted_summary);
    try std.testing.expectEqualStrings("new question", resumed.history[1].assistant.user.text);

    var session_dir = try temp.root.sessions.?.dir.openDir(
        std.testing.io,
        initial.id,
        .{},
    );
    defer session_dir.close(std.testing.io);
    var event_file = try session_dir.openFile(std.testing.io, "events.jsonl", .{});
    defer event_file.close(std.testing.io);
    const bytes = try io_mod.readFileToEnd(alloc, &event_file, 1024 * 1024);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "old question") != null);
}

test "language metadata failure retains ownership of the committed work identity" {
    // The metadata pathname fails after the conversation append; no sync fails.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "language-work-failure", 10);
    defer initial.deinit(alloc);
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    loaded.freshly_started = false;
    try loaded.log.dir.dir.deleteFile(std.testing.io, "session.json");
    try loaded.log.dir.dir.createDir(std.testing.io, "session.json", private_dir_permissions);
    try std.testing.expectError(error.SessionPersistenceUncertain, loaded.appendEvent(alloc, .{ .history_turn_committed = .{
        .work_id = @constCast("committed-work"),
        .conversation_language = .literal("fr"),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .turn = .{ .assistant = .{ .user = .{ .text = @constCast("Bonjour") }, .assistant = @constCast("Salut") } },
    } }, 20));
    try std.testing.expectEqualStrings("committed-work", loaded.state.last_subagent_work_id.?);
    try std.testing.expectError(error.SessionPersistenceUncertain, loaded.requireWritable());
}

test "conversation writer checkpoint batch caches retained upcoming steps" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("covered step") },
        .{ .assistant = @constCast("retained step") },
        .{ .assistant = @constCast("new step") },
    };
    const user: types.UserTurn = .{ .text = @constCast("request") };
    const summary: types.CompactedSummaryHistoryTurn = .{ .summary = @constCast("summary"), .removed_turn_count = 0, .compaction_count = 1 };
    try writer.appendContextCompaction(alloc, 1, summary, .{
        .user = user,
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..2] },
    }, .{ .tool_steps = 1 });
    try writer.appendContextCompaction(alloc, 2, summary, .{
        .user = user,
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[1..3] },
    }, .{ .tool_steps = 1 });
    try writer.appendHistoryTurn(alloc, 3, .{ .assistant = .{
        .user = user,
        .assistant = @constCast("final reply"),
        .execution = .{ .tool_steps = steps[2..3] },
    } });
    const bytes = try writer.readAllForTest(alloc);
    defer alloc.free(bytes);
    for ([_][]const u8{ "covered step", "retained step", "new step" }) |text| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, text));
    }
}

test "conversation writer rolls back cached progress with single and batch appends" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fail_rollback| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
        var writer = try ConversationWriter.init(alloc, file);
        defer writer.deinit();
        _ = try writer.append(alloc, 1, .{ .user = .{ .text = "request" } });
        _ = try writer.append(alloc, 1, .{ .assistant = .{ .text = "pending lookahead" } });
        const Fault = struct {
            calls: usize = 0,
            fail_rollback: bool,
            fn sync(ctx: ?*anyopaque, target: std.Io.File) !void {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                self.calls += 1;
                if (self.calls == 1 or (self.fail_rollback and self.calls == 2)) return error.InjectedSyncFailure;
                try io_mod.syncFile(target);
            }
        };
        var fault = Fault{ .fail_rollback = fail_rollback };
        writer.test_sync_ops = .{ .ctx = &fault, .sync_file = Fault.sync };
        const before = writer.progress.?;
        const bytes_before = writer.committed_bytes;
        try std.testing.expectError(if (fail_rollback) error.SessionPersistenceUncertain else error.InjectedSyncFailure, writer.append(alloc, 2, .{
            .context_checkpoint = .{ .covers_through_seq = 2, .summary = "failed cut" },
        }));
        try std.testing.expect(std.meta.eql(before, writer.progress.?));
        try std.testing.expectEqual(@as(u64, 0), writer.latest_checkpoint_coverage);
        try std.testing.expectEqual(bytes_before, writer.committed_bytes);
        try std.testing.expectEqual(bytes_before, try file.length(std.testing.io));
        if (fail_rollback) continue;
        _ = try writer.append(alloc, 2, .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "accepted cut" } });
        _ = try writer.append(alloc, 2, .{ .assistant = .{ .text = "retained step", .standalone_response = true } });
        var steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("retained step") }};
        const turn: types.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("request") },
            .assistant = @constCast("final reply"),
            .execution = .{ .tool_steps = &steps },
        } };
        const batch_before = writer.progress.?;
        fault.calls = 0;
        try std.testing.expectError(error.InjectedSyncFailure, writer.appendHistoryTurn(alloc, 3, turn));
        try std.testing.expect(std.meta.eql(batch_before, writer.progress.?));
        try std.testing.expectEqual(@as(u64, 4), writer.last_seq);
        try writer.appendHistoryTurn(alloc, 3, turn);
        try std.testing.expectEqual(@as(u64, 6), writer.last_seq);
        try std.testing.expectEqual(@as(usize, 1), writer.progress.?.point.turns);
    }
}

test "conversation writer restores cached progress at truncated turn boundaries" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |checkpoint| {
        for ([_]bool{ false, true }) |torn_record| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var retained_bytes: u64 = 0;
            var retained_seq: u64 = 0;
            {
                const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
                var writer = try ConversationWriter.init(alloc, file);
                defer writer.deinit();
                try writer.appendHistoryTurn(alloc, 1, .{ .assistant = .{
                    .user = .{ .text = @constCast("old request") },
                    .assistant = @constCast("old answer"),
                } });
                retained_bytes = writer.committed_bytes;
                retained_seq = writer.last_seq;
                _ = try writer.append(alloc, 2, .{ .user = .{ .text = "active request" } });
                _ = try writer.append(alloc, 2, .{ .assistant = .{ .text = "retained step", .standalone_response = true } });
                if (checkpoint) {
                    _ = try writer.append(alloc, 2, .{ .context_checkpoint = .{ .covers_through_seq = 4, .summary = "covered old turn and user" } });
                    retained_bytes = writer.committed_bytes;
                    retained_seq = writer.last_seq;
                }
                _ = try writer.append(alloc, 3, .{ .assistant = .{ .text = "discarded step", .standalone_response = true } });
                _ = try writer.append(alloc, 3, .{ .steering = .{ .text = "discarded steering" } });
                _ = try writer.append(alloc, 3, .{ .tool_call = .{ .call_id = "discarded-call", .tool_name = "shell", .arguments_json = "{}" } });
                if (torn_record) try file.writePositionalAll(std.testing.io, "{\"seq\":", writer.committed_bytes);
            }
            const file = try tmp.dir.openFile(std.testing.io, events_file, .{ .mode = .read_write });
            var writer = try ConversationWriter.init(alloc, file);
            defer writer.deinit();
            try std.testing.expectEqual(retained_seq, writer.last_seq);
            try std.testing.expectEqual(retained_bytes, writer.committed_bytes);
            try std.testing.expectEqual(retained_bytes, try file.length(std.testing.io));
            try std.testing.expectEqual(@as(usize, 0), writer.pendingToolCallCount());
            try std.testing.expectEqual(@as(usize, 0), writer.pending_tool_call_index.count());
            try std.testing.expectEqual(checkpoint, writer.turn_open);
            try std.testing.expectEqual(@as(usize, if (checkpoint) 1 else 0), writer.progress.?.point.tool_steps);
            try std.testing.expectEqual(@as(usize, if (checkpoint) 0 else 1), writer.progress.?.point.turns);
            try std.testing.expectEqual(@as(usize, 0), writer.progress.?.point.steering);
            var steps = [_]types.ToolExecutionStep{.{ .assistant = @constCast("retained step") }};
            try writer.appendHistoryTurn(alloc, 4, .{ .assistant = .{
                .user = .{ .text = @constCast("active request") },
                .assistant = @constCast("final reply"),
                .execution = .{ .tool_steps = if (checkpoint) &steps else &.{} },
            } });
            const bytes = try writer.readAllForTest(alloc);
            defer alloc.free(bytes);
            try std.testing.expect(std.mem.find(u8, bytes, "discarded") == null);
            try std.testing.expectEqual(@as(usize, if (checkpoint) 1 else 0), std.mem.count(u8, bytes, "retained step"));
        }
    }
}

test "conversation writer pending index survives swap removal rollback and interruption" {
    const alloc = std.testing.allocator;
    // Rollback is driven by the injected sync fault; real durability is not under test.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    _ = try writer.append(alloc, 1, .{ .user = .{ .text = "request" } });
    var id_buffers: [4][32]u8 = undefined;
    var ids: [4][]const u8 = undefined;
    for (&ids, &id_buffers, 0..) |*id, *buffer, index| {
        id.* = try std.fmt.bufPrint(buffer, "call-{d}", .{index});
        _ = try writer.append(alloc, 1, .{ .tool_call = .{ .call_id = id.*, .tool_name = "shell", .arguments_json = "{}" } });
    }
    try std.testing.expectError(error.DuplicateToolCall, writer.append(alloc, 1, .{ .tool_call = .{ .call_id = ids[0], .tool_name = "shell", .arguments_json = "{}" } }));
    var result: session_event.ConversationToolResult = .{
        .call_id = ids[0],
        .tool_name = "other-tool",
        .status = .success,
        .artifact_ref = "sha256:output",
        .stored_bytes = 0,
        .completeness = .complete,
    };
    try std.testing.expectError(error.ToolIdentityMismatch, writer.append(alloc, 1, .{ .tool_result = result }));
    result.tool_name = "shell";
    const Fault = struct {
        fail_next: bool = true,
        fn sync(ctx: ?*anyopaque, target: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail_next) {
                self.fail_next = false;
                return error.InjectedSyncFailure;
            }
            try io_mod.syncFile(target);
        }
    };
    var fault: Fault = .{};
    writer.test_sync_ops = .{ .ctx = &fault, .sync_file = Fault.sync };
    try std.testing.expectError(error.InjectedSyncFailure, writer.append(alloc, 1, .{ .tool_result = result }));
    try std.testing.expectEqual(@as(usize, 4), writer.pendingToolCallCount());
    try std.testing.expectEqual(@as(usize, 4), writer.progress.?.pending);
    for (ids[0..2], 0..) |id, index| {
        result.call_id = id;
        _ = try writer.append(alloc, 1, .{ .tool_result = result });
        try std.testing.expectEqual(@as(usize, 3) - index, writer.pendingToolCallCount());
        try std.testing.expect(writer.pending_tool_call_index.get(id) == null);
        for (writer.pending_tool_calls.items, 0..) |pending, position| {
            try std.testing.expectEqual(position, writer.pending_tool_call_index.get(pending.call_id).?);
        }
    }
    try std.testing.expectError(error.OrphanToolResult, writer.append(alloc, 1, .{ .tool_result = result }));
    _ = try writer.append(alloc, 2, .{ .interrupted = .{ .reason = .cancelled } });
    try std.testing.expectEqual(@as(usize, 0), writer.pending_tool_call_index.count());
    try std.testing.expectEqual(@as(usize, 0), writer.progress.?.pending);
    _ = try writer.append(alloc, 3, .{ .user = .{ .text = "reuse call id" } });
    _ = try writer.append(alloc, 3, .{ .tool_call = .{ .call_id = ids[3], .tool_name = "shell", .arguments_json = "{}" } });
    result.call_id = ids[3];
    _ = try writer.append(alloc, 3, .{ .tool_result = result });
    _ = try writer.append(alloc, 3, .{ .turn_completed = .{} });
}

test "conversation writer preserves invalid checkpoint suffix until replacement" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, events_file, .{ .read = true });
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    _ = try writer.append(alloc, 1, .{ .user = .{ .text = "request" } });
    _ = try writer.append(alloc, 1, .{ .tool_call = .{ .call_id = "call", .tool_name = "shell", .arguments_json = "{}" } });
    _ = try writer.append(alloc, 1, .{ .tool_result = .{
        .call_id = "call",
        .tool_name = "shell",
        .status = .success,
        .artifact_ref = "sha256:output",
        .stored_bytes = 0,
        .completeness = .complete,
    } });
    // Transition validation permits covering an already completed call. The
    // old finalization scan rejects its orphaned retained result, not append.
    _ = try writer.append(alloc, 2, .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "inside completed tool group" } });
    try std.testing.expect(writer.progress == null);
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("request") },
        .assistant = @constCast("final reply"),
    } };
    try std.testing.expectError(error.InvalidConversationFrame, writer.appendHistoryTurn(alloc, 3, turn));
    _ = try writer.append(alloc, 3, .{ .context_checkpoint = .{ .covers_through_seq = writer.last_seq, .summary = "replace invalid suffix" } });
    try writer.appendHistoryTurn(alloc, 4, turn);
}

test "conversation log resume restores exact completed and interrupted pin boundaries" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const pins: types.ConversationPins = .{
        .prefix = .{ .provider = "provider", .model = "model", .messages = &.{ "stable system bytes", null, "" } },
        .response_language = .zh,
        .parts = &.{
            .{ .key = "runtime_overlay", .pinned = "registry first\x00access", .last = "registry last\x00access" },
            .{ .key = "code_mode_prompt", .pinned = "Python and original schemas", .last = "Lua and current schemas" },
        },
        .dynamic_tools = &.{.{ .name = "mcp_echo", .description = "Exact description", .input_schema_json = "{\"type\":\"object\"}" }},
    };
    for ([_]bool{ false, true }) |interrupted| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "pin-boundary", 10);
        defer initial.deinit(alloc);
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            const turn: types.HistoryTurn = if (interrupted)
                .{ .interrupted = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("partial"), .execution = .{ .conversation_pins = pins } } }
            else
                .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("answer"), .execution = .{ .conversation_pins = pins } } };
            _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 1,
                .total_output_tokens = 1,
                .turn = turn,
            } }, 20);
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), resumed.state.history.len);
        const restored = switch (resumed.state.history[0]) {
            .assistant => |entry| entry.execution.conversation_pins,
            .interrupted => |entry| entry.execution.conversation_pins,
            .compacted_summary => unreachable,
        };
        try std.testing.expectEqualDeep(pins, restored.?);
        var runtime: session.SessionRuntime = .{};
        defer runtime.deinit(alloc);
        try runtime.restore(alloc, .literal("en"), resumed.state.history);
        const prefix = try runtime.agent.pinStablePrefix(alloc, "provider", "model", &.{});
        try std.testing.expectEqualStrings("stable system bytes", prefix[0].content.?);
    }
}

test "compaction resume clears retained old pins and retains postcheckpoint terminal pins" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const pins: types.ConversationPins = .{
        .prefix = .{ .provider = "provider", .model = "model", .messages = &.{"selected prefix"} },
        .parts = &.{.{ .key = "runtime_overlay", .pinned = "first", .last = "last" }},
    };
    for ([_]bool{ false, true }) |post_checkpoint_turn| {
        var temp = try TempRoot.init(alloc);
        defer temp.deinit(alloc);
        var initial = try testState(alloc, "compacted-pins", 10);
        defer initial.deinit(alloc);
        {
            var loaded = try temp.root.startConversationSession(alloc, initial, .{});
            defer loaded.deinit(alloc);
            for (0..2) |_| {
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = .literal("en"),
                    .total_input_tokens = 1,
                    .total_output_tokens = 1,
                    .turn = .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("answer"), .execution = .{ .conversation_pins = pins } } },
                } }, 20);
            }
            _ = try loaded.commitContextCompaction(alloc, .{
                .summary = @constCast("<context_handoff>Summary.</context_handoff>"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            }, null, .{ .turns = 1 }, 30);
            if (post_checkpoint_turn) {
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = .literal("en"),
                    .total_input_tokens = 1,
                    .total_output_tokens = 1,
                    .turn = .{ .interrupted = .{ .user = .{ .text = @constCast("continued request") }, .execution = .{ .conversation_pins = pins } } },
                } }, 40);
            }
        }
        var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, if (post_checkpoint_turn) 3 else 2), resumed.state.history.len);
        try std.testing.expect(resumed.state.history[1].assistant.execution.conversation_pins == null);
        if (post_checkpoint_turn) try std.testing.expectEqualDeep(pins, resumed.state.history[2].interrupted.execution.conversation_pins.?);
        var runtime: session.SessionRuntime = .{};
        defer runtime.deinit(alloc);
        try runtime.restore(alloc, .literal("en"), resumed.state.history);
        try std.testing.expectEqual(post_checkpoint_turn, runtime.agent.prefixIsPinned());
    }
}

test "CoT review records replay once across checkpoint and terminal append" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = tmp.dir };
    const file = try createManagedFile(&dir, events_file);
    var writer = try ConversationWriter.init(alloc, file);
    defer writer.deinit();
    var reviews = [_]types.PersistedCotReview{.{ .review = .{
        .signals = .{ .conflict = 0.9, .overthinking = 0.2 },
        .problems = &.{.{ .type = .premature_stop, .quote = "I will stop", .evidence = "The task remains actionable." }},
        .original_reasoning = "ORIGINAL_REVIEW_LOG",
        .revised_reasoning = "REVISED_REVIEW_LOG",
    }, .created_at_ms = 100 }};
    const user: types.UserTurn = .{ .text = @constCast("Continue working") };
    const summary: types.CompactedSummaryHistoryTurn = .{ .summary = @constCast("summary"), .removed_turn_count = 0, .compaction_count = 1 };
    try writer.appendContextCompaction(alloc, 101, summary, .{
        .user = user,
        .assistant = @constCast(""),
        .execution = .{ .cot_reviews = &reviews },
    }, .{});
    try writer.appendHistoryTurn(alloc, 102, .{ .assistant = .{
        .user = user,
        .assistant = @constCast("Accepted reply"),
        .execution = .{ .cot_reviews = &reviews },
    } });
    const bytes = try writer.readAllForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"cot_review\""));
    const archive = try loadConversationHistoryRange(alloc, &dir, 0, 1);
    defer types.freeHistoryTurnSlice(alloc, archive);
    try std.testing.expectEqual(@as(usize, 1), archive.len);
    try std.testing.expectEqualDeep(reviews[0], archive[0].assistant.execution.cot_reviews[0]);
    try std.testing.expectEqual(@as(usize, 0), archive[0].assistant.execution.steering.len);
}

fn dupeRecoveryCheckpointInArena(
    arena_alloc: Allocator,
    checkpoint: session_codec.RecoveryCheckpoint,
) !session_codec.RecoveryCheckpoint {
    var shallow = checkpoint;
    shallow.execution.tool_steps = &.{};
    var copy = try shallow.dupe(arena_alloc);
    if (checkpoint.execution.tool_steps.len == 0) return copy;

    const steps = try arena_alloc.alloc(types.ToolExecutionStep, checkpoint.execution.tool_steps.len);
    for (checkpoint.execution.tool_steps, steps) |step, *dest| {
        dest.* = .{
            .assistant = if (step.assistant) |text| try mem_utils.dupe(arena_alloc, text) else null,
            .created_at_ms = step.created_at_ms,
            .assistant_created_at_ms = step.assistant_created_at_ms,
            .tool_calls = try types.dupeToolCallSlice(arena_alloc, step.tool_calls),
            .tool_results = try dupePersistedToolResultsInArena(arena_alloc, step.tool_results),
            .provider_replay = if (step.provider_replay) |replay| try types.dupeProviderReplay(arena_alloc, replay) else null,
        };
    }
    copy.execution.tool_steps = steps;
    return copy;
}

fn dupePersistedToolResultsInArena(
    arena_alloc: Allocator,
    results: []const types.PersistedToolResult,
) ![]types.PersistedToolResult {
    if (results.len == 0) return &.{};
    const copies = try arena_alloc.alloc(types.PersistedToolResult, results.len);
    for (results, copies) |result, *dest| {
        const output = try mem_utils.dupe(arena_alloc, result.output);
        var preview: ?[]u8 = null;
        if (result.preview) |text| {
            if (result.output_handle != null and text.len > 0) {
                if (std.mem.find(u8, output, text)) |start| {
                    preview = output[start .. start + text.len];
                } else {
                    preview = try mem_utils.dupe(arena_alloc, text);
                }
            } else {
                preview = try mem_utils.dupe(arena_alloc, text);
            }
        }
        dest.* = .{
            .tool_images = try types.dupeToolImages(arena_alloc, result.tool_images),
            .tool_image_handle = if (result.tool_image_handle) |handle| try mem_utils.dupe(arena_alloc, handle) else null,
            .tool_call_id = try mem_utils.dupe(arena_alloc, result.tool_call_id),
            .tool_name = try mem_utils.dupe(arena_alloc, result.tool_name),
            .status = result.status,
            .output = output,
            .output_handle = if (result.output_handle) |handle| try mem_utils.dupe(arena_alloc, handle) else null,
            .preview = preview,
            .output_bytes = result.output_bytes,
            .stored_output_bytes = result.stored_output_bytes,
            .truncated = result.truncated,
            .provider_native = result.provider_native,
            .native = if (result.native) |value| try types.dupeNativeToolResult(arena_alloc, value) else null,
            .review_feedback = result.review_feedback,
            .created_at_ms = result.created_at_ms,
            .permission_feedback = try types.dupePermissionFeedback(arena_alloc, result.permission_feedback),
            .committed_file_presentation = if (result.committed_file_presentation) |presentation|
                try types.dupeCommittedFilePresentation(arena_alloc, presentation)
            else
                null,
            .command_output_replay = if (result.command_output_replay) |replay|
                try types.dupeCommandOutputReplay(arena_alloc, replay)
            else
                null,
            .command_process_presentation = result.command_process_presentation,
            .terminal_action_presentation = result.terminal_action_presentation,
        };
    }
    return copies;
}

test "recovery checkpoint arena aliases stored preview and swaps cleanly without leaks" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-recovery-arena", 10);
    defer initial.deinit(alloc);

    const preview = "stored preview body line 1\nstored preview body line 2";
    const full_output = "Stored result (handle=result-1):\n" ++ preview ++ "\nRead more with read_tool_result.";
    var calls = [_]types.ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast(full_output),
        .output_handle = @constCast("result-1"),
        .preview = @constCast(preview),
        .output_bytes = 8192,
        .stored_output_bytes = 8192,
        .truncated = true,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("analyze repo") },
        .assistant_source = @constCast("working"),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };

    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);
    _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 20);
    try std.testing.expect(loaded.recovery_checkpoint_arena != null);
    const saved = loaded.state.recovery_checkpoint.?.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(full_output, saved.output);
    try std.testing.expectEqualStrings(preview, saved.preview.?);
    const base = @intFromPtr(saved.output.ptr);
    const ptr = @intFromPtr(saved.preview.?.ptr);
    try std.testing.expect(ptr >= base and ptr + saved.preview.?.len <= base + saved.output.len);

    // Replacing and clearing release prior arenas cleanly without leaks.
    checkpoint.turn_id = 2;
    _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 21);
    try std.testing.expectEqual(@as(u64, 2), loaded.state.recovery_checkpoint.?.turn_id);
    _ = try loaded.appendEvent(alloc, .recovery_checkpoint_cleared, 22);
    try std.testing.expect(loaded.state.recovery_checkpoint == null);
    try std.testing.expect(loaded.recovery_checkpoint_arena == null);
}

test "reloaded checkpoint records retained turns and active pre-compaction tool steps for tail strip" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "conversation-retained-tail-strip", 10);
    defer initial.deinit(alloc);

    const provider_id = model_provider.ProviderId.boundForTest("local");
    {
        var loaded = try temp.root.startConversationSession(alloc, initial, .{});
        defer loaded.deinit(alloc);

        // Turn 1 (will be compacted away)
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("turn 1 old") },
                .assistant = @constCast("turn 1 reply"),
            } },
        } }, 20);
        // Turn 2 (will be retained across compaction)
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 2,
            .total_output_tokens = 2,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("turn 2 retained") },
                .assistant = @constCast("turn 2 reply"),
                .provider_replay = .{ .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" }, .parts_json = "{\"reasoning_content\":\"STALE_T2\",\"_tool_call_ids\":[]}" },
            } },
        } }, 30);

        // Turn 3 starts, runs 1 tool step before compaction (retained active step), compacts, then runs 1 post-compaction step and completes.
        var pre_calls = [_]types.ToolCall{.{ .id = "call_pre", .name = "read_file", .arguments_json = "{\"path\":\"a.zig\"}" }};
        var pre_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("call_pre"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("pre output"),
            .output_handle = @constCast("pre-result.log"),
            .output_bytes = 10,
            .stored_output_bytes = 10,
        }};
        var pre_steps = [_]types.ToolExecutionStep{.{
            .assistant = @constCast("pre step"),
            .tool_calls = &pre_calls,
            .tool_results = &pre_results,
            .provider_replay = .{ .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" }, .parts_json = "{\"reasoning_content\":\"STALE_T3_PRE\",\"_tool_call_ids\":[\"call_pre\"]}" },
        }};
        _ = try loaded.commitContextCompaction(alloc, .{
            .summary = @constCast("<context_handoff>compacted turn 1</context_handoff>"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        }, .{
            .user = .{ .text = @constCast("turn 3 active") },
            .assistant = @constCast(""),
            .execution = .{ .tool_steps = &pre_steps },
        }, .{ .turns = 1 }, 40);

        var post_calls = [_]types.ToolCall{.{ .id = "call_post", .name = "read_file", .arguments_json = "{\"path\":\"b.zig\"}" }};
        var post_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("call_post"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("post output"),
            .output_handle = @constCast("post-result.log"),
            .output_bytes = 11,
            .stored_output_bytes = 11,
        }};
        var full_t3_steps = [_]types.ToolExecutionStep{
            pre_steps[0],
            .{
                .assistant = @constCast("post step"),
                .tool_calls = &post_calls,
                .tool_results = &post_results,
                .provider_replay = .{ .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" }, .parts_json = "{\"reasoning_content\":\"FRESH_T3_POST\",\"_tool_call_ids\":[\"call_post\"]}" },
            },
        };
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 3,
            .total_output_tokens = 3,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("turn 3 active") },
                .assistant = @constCast("turn 3 reply"),
                .execution = .{ .tool_steps = &full_t3_steps },
                .provider_replay = .{ .source = .{ .provider = provider_id, .model = "deepseek-v4.1-flash-1214" }, .parts_json = "{\"reasoning_content\":\"FRESH_T3_REPLY\",\"_tool_call_ids\":[]}" },
            } },
        } }, 50);
    }

    var resumed = try temp.root.resumeForWrite(alloc, initial.id, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), resumed.state.history.len);
    const cp = resumed.state.history[0].compacted_summary;
    try std.testing.expectEqual(@as(usize, 1), cp.retained_turn_count);
    try std.testing.expectEqual(@as(usize, 1), cp.retained_active_tool_steps);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    const retained_end = try session.appendActiveContextHistoryChatMessagesWithRetainedEnd(
        arena_state.allocator(),
        &messages,
        resumed.state.history,
        0,
    );
    // [0]=handoff, [1]=t2 user, [2]=t2 assistant, [3]=t3 user, [4]=t3 pre step asst, [5]=t3 pre tool -> retained_end=6
    // [6]=t3 post step asst, [7]=t3 post tool, [8]=t3 final reply
    try std.testing.expectEqual(@as(usize, 6), retained_end);
    try std.testing.expectEqual(@as(usize, 9), messages.items.len);
    try std.testing.expectEqualStrings("pre step", messages.items[4].content.?);
    try std.testing.expectEqualStrings("post step", messages.items[6].content.?);
}

test "multi-step recovery checkpoint spills scale linearly with step count" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var temp = try TempRoot.init(alloc);
    defer temp.deinit(alloc);
    var initial = try testState(alloc, "multi-step-checkpoint-spills", 10);
    defer initial.deinit(alloc);
    var loaded = try temp.root.startConversationSession(alloc, initial, .{});
    defer loaded.deinit(alloc);

    const Counter = struct {
        file_syncs: usize = 0,
        dir_syncs: usize = 0,

        fn syncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.file_syncs += 1;
            try io_mod.syncFile(file);
        }

        fn syncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.dir_syncs += 1;
            try io_mod.syncVerifiedDir(dir);
        }
    };

    const step_count: usize = 5;
    var calls: [step_count][1]types.ToolCall = undefined;
    var results: [step_count][1]types.PersistedToolResult = undefined;
    var steps: [step_count]types.ToolExecutionStep = undefined;
    var call_ids: [step_count][]u8 = undefined;
    var outputs: [step_count][]u8 = undefined;
    var diffs: [step_count][]u8 = undefined;

    for (0..step_count) |i| {
        call_ids[i] = try std.fmt.allocPrint(alloc, "call-step-{d}", .{i});
        outputs[i] = try alloc.alloc(u8, recovery_checkpoint_inline_output_max_bytes + 1);
        @memset(outputs[i], @as(u8, 'a' + @as(u8, @intCast(i % 26))));
        diffs[i] = try alloc.alloc(u8, file_presentation_inline_max_bytes + 1);
        @memset(diffs[i], @as(u8, 'A' + @as(u8, @intCast(i % 26))));

        calls[i][0] = .{ .id = call_ids[i], .name = "edit_file", .arguments_json = "{}" };
        results[i][0] = .{
            .tool_call_id = call_ids[i],
            .tool_name = @constCast("edit_file"),
            .status = .success,
            .output = outputs[i],
            .output_bytes = outputs[i].len,
            .stored_output_bytes = outputs[i].len,
            .committed_file_presentation = .{
                .path = "src/step.zig",
                .kind = .edited,
                .lines = &.{},
                .additions = 1,
                .deletions = 1,
                .truncated = false,
                .previous_content = diffs[i],
                .after_content = null,
            },
        };
        steps[i] = .{
            .assistant = @constCast("step"),
            .tool_calls = &calls[i],
            .tool_results = &results[i],
        };
    }
    defer for (0..step_count) |i| {
        alloc.free(call_ids[i]);
        alloc.free(outputs[i]);
        alloc.free(diffs[i]);
    };

    var counter = Counter{};
    const counting_ops: io_mod.DurableOps = .{
        .ctx = &counter,
        .sync_file = Counter.syncFile,
        .sync_dir = Counter.syncDir,
    };

    for (0..step_count) |i| {
        const checkpoint: session_codec.RecoveryCheckpoint = .{
            .turn_id = 1,
            .user = .{ .text = @constCast("run multi-step turn") },
            .assistant_source = @constCast(""),
            .execution = .{ .tool_steps = steps[0 .. i + 1] },
            .cause = .network_interrupted,
            .action = .retrying_request,
            .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 1,
        };
        var projection_arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(projection_arena);
        const projected = try spillRecoveryCheckpointOutputsWithOps(
            projection_arena.allocator(),
            &loaded.log.dir,
            checkpoint,
            counting_ops,
        );
        try std.testing.expectEqual(i + 1, projected.execution.tool_steps.len);
        const latest = projected.execution.tool_steps[i].tool_results[0];
        try std.testing.expect(latest.output_handle != null);
        try std.testing.expectEqual(@as(usize, 0), latest.output.len);
        try std.testing.expect(latest.committed_file_presentation.?.content_handle != null);
        // Each step adds exactly 1 large output and 1 oversized diff, so total
        // durable syncs grow linearly (2 per step) rather than quadratically.
        try std.testing.expectEqual(2 * (i + 1), counter.file_syncs);
        try std.testing.expectEqual(2 * (i + 1), counter.dir_syncs);
    }
}
