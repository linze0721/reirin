//! Independent root streams under the owning session's background namespace.
//! The coordinator serializes Store calls and locks the owner's sink while
//! detaching. This module never acquires, transfers or releases a session lock.
const std = @import("std");
const test_tier = @import("test_tier");
const io = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const session = @import("session.zig");
const log = @import("session_log.zig");
const codec = @import("session_codec.zig");
const tree_mod = @import("session_tree.zig");
const usage = @import("session_usage.zig");
const usage_sidecar = @import("session_usage_sidecar.zig");
const session_child_store = @import("session_child_store.zig");
const Allocator = std.mem.Allocator;
const max_bytes = 64 * 1024 * 1024;

pub const TurnId = u64;
pub const Outcome = enum { completed, failed, cancelled, interrupted };
const result_scope_note = "Background turn result. The changed_files field lists tracked changed files; shell-command edits may not be listed.\n\n";

/// Provenance supplied by the root owner, never guessed from matching text.
pub const HistoryRange = struct {
    start: usize = 0,
    count: usize = 0,

    pub fn afterCompaction(self: HistoryRange, history: []const types.HistoryTurn, cut: types.ContextHistoryCut) HistoryRange {
        std.debug.assert(self.start <= history.len and self.count <= history.len - self.start);
        const end = self.start + self.count;
        var result: HistoryRange = .{};
        var raw_turn: usize = 0;
        var retained_index: usize = 1; // The new summary belongs to this root.
        for (history, 0..) |turn, index| {
            if (turn == .compacted_summary) continue;
            defer raw_turn += 1;
            if (raw_turn < cut.turns) continue;
            if (index >= self.start and index < end) {
                if (result.count == 0) result.start = retained_index;
                result.count += 1;
            }
            retained_index += 1;
        }
        return result;
    }
};

pub const HistorySnapshot = struct {
    turns: []const types.HistoryTurn = &.{},
    inherited: HistoryRange = .{},
};

pub const State = enum {
    prepared,
    running,
    completed,
    failed,
    cancelled,
    interrupted,

    pub fn outcome(self: State) ?Outcome {
        return switch (self) {
            .prepared, .running => null,
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
            .interrupted => .interrupted,
        };
    }
};
/// An attachment reserves a result for its recipient from admission. It is
/// final only once the recipient commits history containing the reminder;
/// otherwise retirement or resume returns the result to pending.
pub const Attachment = struct { recipient_turn_id: TurnId, reminder_id: []const u8, delivered: bool = false };
pub const Record = struct {
    version: u8 = 1,
    turn_id: TurnId,
    request: []const u8,
    host_continuation: bool = false,
    state: State,
    base_seq: u64,
    base_selected: tree_mod.NodeId,
    base_revision: u64,
    base_close_tail: bool = false,
    final_reply: []const u8 = "",
    changed_files: []const []const u8 = &.{},
    /// Workspace capture references. Stored in `workspace_file`, not in
    /// record.json, whose strict shape older readers decode.
    before_checkpoint: ?[]const u8 = null,
    checkpoint: ?[]const u8 = null,
    /// Prepared identity is not delivery: only a matching durable reminder in
    /// history/recovery, or attachment below, acknowledges the result.
    candidate_attachment: ?Attachment = null,
    attachment: ?Attachment = null,

    pub fn jsonStringify(self: Record, jws: anytype) !void {
        try jws.beginObject();
        inline for (std.meta.fields(Record)) |field| {
            if (comptime isWorkspaceField(field.name)) continue;
            try jws.objectField(field.name);
            try jws.write(@field(self, field.name));
        }
        try jws.endObject();
    }

    fn isWorkspaceField(comptime name: []const u8) bool {
        return std.mem.eql(u8, name, "before_checkpoint") or std.mem.eql(u8, name, "checkpoint");
    }
};

const workspace_file = "workspace.json";
const WorkspaceRefs = struct { before_checkpoint: ?[]const u8 = null, checkpoint: ?[]const u8 = null };

/// Publishes changed workspace references before record.json, so a crash
/// between the two leaves at most an association the record never contradicts.
fn writeRecord(alloc: Allocator, dir: *io.VerifiedDir, record: Record, previous: ?Record) !void {
    const refs: WorkspaceRefs = .{ .before_checkpoint = record.before_checkpoint, .checkpoint = record.checkpoint };
    const unchanged = if (previous) |prior|
        mem_utils.optionalEql(prior.before_checkpoint, refs.before_checkpoint) and mem_utils.optionalEql(prior.checkpoint, refs.checkpoint)
    else
        refs.before_checkpoint == null and refs.checkpoint == null;
    if (!unchanged) try writeJson(alloc, dir, workspace_file, refs);
    try writeJson(alloc, dir, "record.json", record);
}

/// Fills references absent from a parsed record; a missing, torn, or invalid
/// sidecar means no references. Inline values from earlier branch records win
/// and move into the sidecar, since the next record save omits them.
fn adoptWorkspaceRefs(alloc: Allocator, arena: Allocator, dir: *io.VerifiedDir, record: *Record) !void {
    if (record.before_checkpoint != null or record.checkpoint != null) {
        return writeJson(alloc, dir, workspace_file, WorkspaceRefs{ .before_checkpoint = record.before_checkpoint, .checkpoint = record.checkpoint });
    }
    const bytes = readOptional(arena, dir, workspace_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    } orelse return;
    const refs = std.json.parseFromSliceLeaky(WorkspaceRefs, arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    record.before_checkpoint = refs.before_checkpoint;
    record.checkpoint = refs.checkpoint;
}

/// Every point follows a durable write or deletion. A failure after prepared
/// intentionally leaves a discoverable transaction for writable resume.
pub const Boundary = enum {
    background_namespace_synced,
    namespace_synced,
    turn_id_synced,
    admission_synced,
    admission_changes_synced,
    turn_directory_synced,
    base_synced,
    stream_synced,
    checkpoint_synced,
    prepared_synced,
    tree_events_synced,
    tree_graph_synced,
    tree_metadata_synced,
    head_synced,
    canonical_recovery_cleared,
    handoff_committed,
    history_synced,
    usage_synced,
    changes_synced,
    attachment_prepared,
    result_synced,
    recipient_synced,
    attachment_synced,
    delivery_synced,
    attachment_released,
};
pub const FaultHook = struct {
    context: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, Boundary) anyerror!void = null,
    recovery_ops: io.DurableOps = .{},

    fn reached(self: FaultHook, boundary: Boundary) !void {
        if (self.callback) |callback| try callback(self.context, boundary);
    }

    fn treeBoundary(context: ?*anyopaque, boundary: tree_mod.PublicationBoundary) !void {
        const self: *const FaultHook = @ptrCast(@alignCast(context.?));
        try self.reached(switch (boundary) {
            .events_synced => .tree_events_synced,
            .tree_synced => .tree_graph_synced,
            .metadata_synced => .tree_metadata_synced,
            .head_synced => .head_synced,
        });
    }
};

pub const AdmissionBoundary = struct {
    history: []types.HistoryTurn,
    events: []u8,
    seq: u64,
    selected: tree_mod.NodeId,
    revision: u64,
    close_tail: bool = false,

    pub fn dupe(self: AdmissionBoundary, alloc: Allocator) !AdmissionBoundary {
        const history = try session.dupeHistoryTurnSlice(alloc, self.history);
        errdefer session.freeHistoryTurnSlice(alloc, history);
        return .{ .history = history, .events = try alloc.dupe(u8, self.events), .seq = self.seq, .selected = self.selected, .revision = self.revision, .close_tail = self.close_tail };
    }

    pub fn deinit(self: *AdmissionBoundary, alloc: Allocator) void {
        session.freeHistoryTurnSlice(alloc, self.history);
        alloc.free(self.events);
        self.* = undefined;
    }
};
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    turns: []const Record,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
pub const Detail = struct {
    alloc: Allocator,
    snapshot: Snapshot,
    history: []types.HistoryTurn,
    checkpoint: ?codec.RecoveryCheckpoint,

    pub fn deinit(self: *Detail) void {
        self.snapshot.deinit();
        session.freeHistoryTurnSlice(self.alloc, self.history);
        if (self.checkpoint) |*checkpoint| checkpoint.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Heap-stable and Store-owned. The execution owner serializes these methods
/// with its sink mutex, including the final callback and handoff rebind.
pub const Stream = struct {
    alloc: Allocator,
    arena: std.heap.ArenaAllocator,
    record: Record,
    // Leaf lock: never acquires coordinator or owner-sink locks. It protects
    // published metadata against UI/outbox snapshots during live file changes.
    record_mutex: std.Io.Mutex = .init,
    dir: ?io.VerifiedDir = null,
    // Borrowed namespace handle; Store closes it after every stream.
    turns_dir: ?io.VerifiedDir = null,
    retired: bool = false,
    stored_seq: u64 = 0,
    artifacts: ?*io.VerifiedDir = null,
    session_id: []const u8,
    writer: ?log.ConversationWriter = null,
    recovery: ?codec.RecoveryCheckpoint = null,
    memory_history: []types.HistoryTurn = &.{},
    // Only this contiguous range is inherited admission context. Compaction
    // summaries and retained execution outside it belong to this root.
    memory_inherited: HistoryRange = .{},
    fault: FaultHook = .{},
    owned_changed_files: ?[][]u8 = null,

    fn deinit(self: *Stream) void {
        if (self.writer) |*writer| writer.deinit();
        if (self.dir) |*dir| dir.close();
        if (self.recovery) |*checkpoint| checkpoint.deinit(self.alloc);
        session.freeHistoryTurnSlice(self.alloc, self.memory_history);
        if (self.owned_changed_files) |paths| self.freeOwnedPaths(paths);
        self.arena.deinit();
        self.alloc.destroy(self);
    }

    pub fn setRecoveryCheckpoint(self: *Stream, checkpoint: codec.RecoveryCheckpoint) !void {
        self.record_mutex.lockUncancelable(io.getIo());
        const matching_id = checkpoint.turn_id == self.record.turn_id;
        const retired = self.retired;
        self.record_mutex.unlock(io.getIo());
        if (retired) return error.BackgroundStreamRetired;
        if (!matching_id) return error.InvalidBackgroundRecovery;
        var copy = try checkpoint.dupe(self.alloc);
        errdefer copy.deinit(self.alloc);
        if (self.dir) |*dir| {
            try log.writeStrictRecoveryCheckpoint(self.alloc, dir, checkpoint, self.writer.?.last_seq, self.fault.recovery_ops);
            try self.fault.reached(.checkpoint_synced);
        }
        if (self.recovery) |*prior| prior.deinit(self.alloc);
        self.recovery = copy;
    }

    pub fn clearRecoveryCheckpoint(self: *Stream) !void {
        try self.requireLiveSink();
        if (self.dir) |*dir| {
            try log.writeStrictRecoveryCheckpoint(self.alloc, dir, null, self.writer.?.last_seq, self.fault.recovery_ops);
            try self.fault.reached(.checkpoint_synced);
        }
        if (self.recovery) |*prior| prior.deinit(self.alloc);
        self.recovery = null;
    }

    pub fn appendFinishedPrompt(self: *Stream, finished: types.FinishedPrompt) !void {
        try self.appendHistoryTurn(finished.turn, io.milliTimestamp());
    }

    pub fn appendHistoryTurn(self: *Stream, turn: types.HistoryTurn, timestamp_ms: i64) !void {
        if (self.isTerminal()) return error.InvalidBackgroundTurnState;
        if (self.writer) |*writer| {
            try log.appendBackgroundHistoryTurn(self.alloc, self.artifacts.?, writer, turn, timestamp_ms);
            try self.fault.reached(.history_synced);
        } else {
            const copy = try session.dupeHistoryTurn(self.alloc, turn);
            errdefer session.freeHistoryTurn(self.alloc, copy);
            const next = try self.alloc.alloc(types.HistoryTurn, self.memory_history.len + 1);
            @memcpy(next[0..self.memory_history.len], self.memory_history);
            next[self.memory_history.len] = copy;
            if (self.memory_history.len != 0) self.alloc.free(self.memory_history);
            self.memory_history = next;
        }
        try self.clearRecoveryCheckpoint();
    }

    pub fn commitContextCompaction(self: *Stream, summary: types.CompactedSummaryHistoryTurn, active_prefix: ?types.AssistantHistoryTurn, retained_from: ?types.ContextHistoryCut) !void {
        if (self.isTerminal()) return error.InvalidBackgroundTurnState;
        if (self.writer) |*writer| {
            try log.compactBackgroundHistory(self.alloc, self.artifacts.?, writer, summary, active_prefix, retained_from, io.milliTimestamp());
            try self.fault.reached(.history_synced);
        } else {
            var source: std.ArrayList(types.HistoryTurn) = .empty;
            defer source.deinit(self.alloc);
            try source.appendSlice(self.alloc, self.memory_history);
            if (active_prefix) |prefix| try source.append(self.alloc, .{ .assistant = prefix });
            const cut = retained_from orelse types.ContextHistoryCut{ .turns = source.items.len };
            const next = try session.prepareCompactedHistory(self.alloc, source.items, summary, cut);
            self.memory_inherited = self.memory_inherited.afterCompaction(source.items, cut);
            session.freeHistoryTurnSlice(self.alloc, self.memory_history);
            self.memory_history = next;
        }
        try self.clearRecoveryCheckpoint();
    }

    pub fn persistUsageCheckpoint(self: *Stream, snapshot: usage.Snapshot) !void {
        try self.requireLiveSink();
        if (self.dir) |*dir| {
            try usage_sidecar.write(self.alloc, dir, self.session_id, snapshot);
            try self.fault.reached(.usage_synced);
        }
    }

    /// The owner supplies successful mutation observations, never a global diff.
    /// Persist while running so an interrupted result retains its attribution.
    pub fn updateChangedFiles(self: *Stream, changed_files: []const []const u8) !void {
        self.record_mutex.lockUncancelable(io.getIo());
        defer self.record_mutex.unlock(io.getIo());
        if (self.record.state.outcome() != null) return error.InvalidBackgroundTurnState;
        if (samePaths(changed_files, self.record.changed_files)) return;
        try self.saveWithChangedFiles(self.record, changed_files, .changes_synced);
    }

    /// Workspace capture metadata is independent of result retirement. The host
    /// retains this stream until its scan joins, including during shutdown.
    pub fn associateWorkspaceCheckpoints(self: *Stream, before: ?[]const u8, after: ?[]const u8) !void {
        self.record_mutex.lockUncancelable(io.getIo());
        defer self.record_mutex.unlock(io.getIo());
        var next = self.record;
        var changed = false;
        if (before) |reference| if (self.record.before_checkpoint == null or !std.mem.eql(u8, self.record.before_checkpoint.?, reference)) {
            next.before_checkpoint = try self.arena.allocator().dupe(u8, reference);
            changed = true;
        };
        if (after) |reference| if (self.record.checkpoint == null or !std.mem.eql(u8, self.record.checkpoint.?, reference)) {
            next.checkpoint = try self.arena.allocator().dupe(u8, reference);
            changed = true;
        };
        if (changed) try self.save(next, .checkpoint_synced);
    }

    // Reuse strings for the normal cumulative-prefix update. The replacement
    // array is owned separately, so superseded versions do not grow the arena.
    fn saveWithChangedFiles(self: *Stream, proposed: Record, paths: []const []const u8, boundary: Boundary) !void {
        if (samePaths(paths, self.record.changed_files)) {
            var next = proposed;
            next.changed_files = self.record.changed_files;
            return self.save(next, boundary);
        }
        const prior = self.owned_changed_files;
        const reused: usize = if (prior) |owned|
            if (paths.len >= owned.len and samePaths(paths[0..owned.len], owned)) owned.len else 0
        else
            0;
        const next_paths: [][]u8 = if (paths.len == 0) &.{} else try self.alloc.alloc([]u8, paths.len);
        var filled: usize = reused;
        if (reused != 0) @memcpy(next_paths[0..reused], prior.?);
        var installed = false;
        defer if (!installed) {
            for (next_paths[reused..filled]) |path| self.alloc.free(path);
            if (next_paths.len != 0) self.alloc.free(next_paths);
        };
        for (paths[reused..], reused..) |path, index| {
            next_paths[index] = try self.alloc.dupe(u8, path);
            filled += 1;
        }
        var next = proposed;
        next.changed_files = next_paths;
        const saved = self.save(next, boundary);
        // A fault callback can report an error after publication. Transfer
        // ownership according to the installed record, not the return value.
        if (self.record.changed_files.ptr == next_paths.ptr and self.record.changed_files.len == next_paths.len) {
            installed = true;
            self.owned_changed_files = next_paths;
            if (prior) |owned| {
                if (reused != 0) {
                    self.alloc.free(owned);
                } else self.freeOwnedPaths(owned);
            }
        }
        try saved;
        std.debug.assert(installed);
    }

    fn freeOwnedPaths(self: *Stream, paths: [][]u8) void {
        for (paths) |path| self.alloc.free(path);
        if (paths.len != 0) self.alloc.free(paths);
    }

    fn releaseInheritedHistory(self: *Stream) !void {
        if (self.turns_dir != null or self.memory_inherited.count == 0) return;
        const start = self.memory_inherited.start;
        const end = start + self.memory_inherited.count;
        const retained_len = self.memory_history.len - self.memory_inherited.count;
        const retained: []types.HistoryTurn = if (retained_len == 0) &.{} else try self.alloc.alloc(types.HistoryTurn, retained_len);
        @memcpy(retained[0..start], self.memory_history[0..start]);
        @memcpy(retained[start..], self.memory_history[end..]);
        for (self.memory_history[start..end]) |turn| session.freeHistoryTurn(self.alloc, turn);
        self.alloc.free(self.memory_history);
        self.memory_history = retained;
        self.memory_inherited = .{};
    }

    fn isTerminal(self: *Stream) bool {
        self.record_mutex.lockUncancelable(io.getIo());
        defer self.record_mutex.unlock(io.getIo());
        return self.retired or self.record.state.outcome() != null;
    }

    fn requireLiveSink(self: *Stream) !void {
        self.record_mutex.lockUncancelable(io.getIo());
        defer self.record_mutex.unlock(io.getIo());
        if (self.retired) return error.BackgroundStreamRetired;
    }

    const DirectoryLease = struct {
        dir: io.VerifiedDir,
        owned: bool,

        fn deinit(self: *DirectoryLease) void {
            if (self.owned) self.dir.close();
        }
    };

    fn directoryLease(self: *Stream) !?DirectoryLease {
        if (self.dir) |dir| return .{ .dir = dir, .owned = false };
        var parent = self.turns_dir orelse return null;
        var name: [20]u8 = undefined;
        return .{ .dir = try openDirectory(&parent, try std.fmt.bufPrint(&name, "{d}", .{self.record.turn_id})), .owned = true };
    }

    fn readHistory(self: *const Stream, alloc: Allocator, lease: ?*DirectoryLease) ![]types.HistoryTurn {
        return if (lease) |value| log.loadBackgroundHistory(alloc, &value.dir) else session.dupeHistoryTurnSlice(alloc, self.memory_history);
    }

    // Owner side work is joined, or this is exclusive writable-resume setup.
    fn closeExecutionHandles(self: *Stream) void {
        if (self.writer) |*writer| {
            self.stored_seq = writer.last_seq;
            writer.deinit();
            self.writer = null;
        }
        if (self.dir) |*dir| {
            dir.close();
            self.dir = null;
        }
        self.retired = true;
    }

    fn dropSavedRecovery(self: *Stream) void {
        if (self.turns_dir == null) return;
        if (self.recovery) |*checkpoint| checkpoint.deinit(self.alloc);
        self.recovery = null;
    }

    // Caller holds record_mutex, or this stream is not yet published.
    fn save(self: *Stream, proposed: Record, boundary: Boundary) !void {
        var lease = try self.directoryLease();
        defer if (lease) |*value| value.deinit();
        if (lease) |*value| {
            try writeRecord(self.alloc, &value.dir, proposed, self.record);
            // Install before the injected process death: in a live process a
            // published result must not be overwritten by a later transition.
            self.record = proposed;
            try self.fault.reached(boundary);
        } else self.record = proposed;
    }
};

const RegisteredAdmission = struct {
    version: u8 = 1,
    turn_id: TurnId,
    seq: u64,
    selected: tree_mod.NodeId,
    revision: u64,
    close_tail: bool,
    changed_files: []const []const u8 = &.{},
};

pub const Store = struct {
    alloc: Allocator,
    canonical: ?*log.LoadedWritableSession,
    session_id: []u8,
    dir: ?io.VerifiedDir = null,
    streams: std.ArrayList(*Stream) = .empty,
    next_id: TurnId = 1,
    fault: FaultHook = .{},
    failed: bool = false,

    /// A null canonical capability is explicitly ephemeral, not a pretend
    /// disk session. Its lifecycle and outbox transitions are otherwise equal.
    pub fn init(alloc: Allocator, canonical: ?*log.LoadedWritableSession, session_id: []const u8) !Store {
        return initWithFault(alloc, canonical, session_id, .{});
    }

    pub fn initWithFault(alloc: Allocator, canonical: ?*log.LoadedWritableSession, session_id: []const u8, fault: FaultHook) !Store {
        var self = Store{ .alloc = alloc, .canonical = canonical, .session_id = try alloc.dupe(u8, session_id), .fault = fault };
        errdefer self.deinit();
        if (canonical) |owner| {
            try owner.requireWritable();
            var background = try io.openOrCreateVerifiedPrivateDir(&owner.log.dir, "background");
            defer background.close();
            try fault.reached(.background_namespace_synced);
            self.dir = try io.openOrCreateVerifiedPrivateDir(&background, "turns");
            try fault.reached(.namespace_synced);
            const counter_bytes = try readOptional(alloc, &self.dir.?, "registry.json");
            defer if (counter_bytes) |bytes| alloc.free(bytes);
            if (counter_bytes) |bytes| {
                const counter = try std.json.parseFromSlice(struct { next_turn_id: TurnId }, alloc, bytes, .{});
                defer counter.deinit();
                if (counter.value.next_turn_id == 0) return error.InvalidBackgroundRegistry;
                self.next_id = counter.value.next_turn_id;
            }
            if (owner.state.recovery_checkpoint) |checkpoint| self.next_id = @max(self.next_id, try std.math.add(u64, checkpoint.turn_id, 1));
            if (try readOptional(alloc, &self.dir.?, "admission.json")) |bytes| {
                defer alloc.free(bytes);
                const admission = try std.json.parseFromSlice(RegisteredAdmission, alloc, bytes, .{});
                defer admission.deinit();
                if (admission.value.version != 1 or admission.value.turn_id == 0) return error.InvalidBackgroundAdmission;
                self.next_id = @max(self.next_id, try std.math.add(u64, admission.value.turn_id, 1));
            }
            var iterator = self.dir.?.dir.iterate();
            while (try iterator.next(io.getIo())) |entry| {
                if (entry.kind != .directory) continue;
                const id = std.fmt.parseInt(TurnId, entry.name, 10) catch continue;
                if (id == 0) return error.InvalidBackgroundRegistry;
                var dir = try openDirectory(&self.dir.?, entry.name);
                var transferred = false;
                defer if (!transferred) dir.close();
                const bytes = try readOptional(alloc, &dir, "record.json") orelse continue;
                defer alloc.free(bytes);
                const stream = try createStream(alloc, self.session_id, &owner.log.dir, self.dir);
                errdefer stream.deinit();
                stream.record = try std.json.parseFromSliceLeaky(Record, stream.arena.allocator(), bytes, .{ .allocate = .alloc_always });
                try validateRecord(stream.record, id);
                try adoptWorkspaceRefs(alloc, stream.arena.allocator(), &dir, &stream.record);
                if (stream.record.state == .prepared) return error.BackgroundHandoffRecoveryRequired;
                stream.dir = dir;
                transferred = true;
                stream.fault = fault;
                const file = try tree_mod.open_events(&stream.dir.?, .read_write);
                stream.writer = log.ConversationWriter.init(alloc, file) catch |err| {
                    file.close(io.getIo());
                    return err;
                };
                stream.writer.?.meta_dir = stream.dir;
                stream.recovery = try log.loadConversationRecoveryCheckpoint(alloc, &stream.dir.?, stream.writer.?.last_seq);
                if (stream.recovery) |checkpoint| if (checkpoint.turn_id != id) return error.InvalidBackgroundRecovery;
                self.next_id = @max(self.next_id, try std.math.add(u64, id, 1));
                if (stream.record.attachment) |attachment| self.next_id = @max(self.next_id, try std.math.add(u64, attachment.recipient_turn_id, 1));
                if (stream.record.candidate_attachment) |attachment| self.next_id = @max(self.next_id, try std.math.add(u64, attachment.recipient_turn_id, 1));
                stream.closeExecutionHandles();
                try self.streams.append(alloc, stream);
            }
            // The durable checkpoint/history is the delivery authority when a
            // process died after recipient fsync but before outbox bookkeeping.
            try self.reconcileAttachments();
            for (self.streams.items) |stream| {
                if (stream.record.state == .running) {
                    const partial = if (stream.recovery) |checkpoint| checkpoint.assistant_source else "";
                    const reply = if (partial.len == 0)
                        "The background turn was interrupted when the session process exited. Its tools were not restarted."
                    else
                        try std.fmt.allocPrint(stream.arena.allocator(), "The background turn was interrupted when the session process exited. Partial reply:\n{s}", .{partial});
                    try self.finish(stream.record.turn_id, .interrupted, reply, stream.record.changed_files);
                }
                stream.dropSavedRecovery();
            }
        }
        return self;
    }

    /// Rebinds borrowed addresses after the host moves into its stable place.
    /// This is the same session capability: no handle or lock is reopened.
    pub fn rebindCanonical(self: *Store, canonical: ?*log.LoadedWritableSession) void {
        std.debug.assert((canonical != null) == (self.canonical != null));
        if (canonical) |owner| std.debug.assert(std.mem.eql(u8, owner.active_id, self.session_id));
        self.canonical = canonical;
        for (self.streams.items) |stream| stream.artifacts = if (canonical) |owner| &owner.log.dir else null;
    }

    pub fn deinit(self: *Store) void {
        for (self.streams.items) |stream| stream.deinit();
        self.streams.deinit(self.alloc);
        if (self.dir) |*dir| dir.close();
        self.alloc.free(self.session_id);
        self.* = undefined;
    }

    pub fn nextTurnId(self: *Store) !TurnId {
        try self.requireHealthy();
        const id = self.next_id;
        const next = try std.math.add(u64, id, 1);
        if (self.dir) |*dir| {
            try writeJson(self.alloc, dir, "registry.json", .{ .next_turn_id = next });
            self.next_id = next;
            try self.fault.reached(.turn_id_synced);
        } else self.next_id = next;
        return id;
    }

    pub fn captureAdmission(self: *Store, history: []const types.HistoryTurn) !AdmissionBoundary {
        try self.requireHealthy();
        // Turns saved by another process (e.g. `reirin ask`) never advanced
        // this registry; reusing their id would alias a finished turn.
        for (history) |turn| if (switch (turn) {
            .assistant => |value| value.user.root_turn_id,
            .interrupted => |value| value.user.root_turn_id,
            .compacted_summary => null,
        }) |id| {
            self.next_id = @max(self.next_id, try std.math.add(u64, id, 1));
        };
        const copied = try session.dupeHistoryTurnSlice(self.alloc, history);
        errdefer session.freeHistoryTurnSlice(self.alloc, copied);
        if (self.canonical) |owner| {
            try owner.requireWritable();
            if (owner.conversation_writer.turn_open or owner.state.recovery_checkpoint != null) return error.SessionTreeBusy;
            var tree = try tree_mod.Tree.load(self.alloc, &owner.log.dir);
            defer tree.deinit();
            return .{ .history = copied, .events = try readEvents(self.alloc, &owner.log.dir), .seq = owner.conversation_writer.last_seq, .selected = tree.doc.selected, .revision = tree.doc.revision, .close_tail = tree.doc.close_tail };
        }
        return .{ .history = copied, .events = try self.alloc.alloc(u8, 0), .seq = 0, .selected = 0, .revision = 0 };
    }

    /// Call for the actual admitted foreground before compaction, checkpoint,
    /// tools, or provider send. Preflight owners must not replace this marker.
    /// Graph nodes remain session-owned; only their exact selection is saved.
    pub fn registerAdmission(self: *Store, turn_id: TurnId, base: *const AdmissionBoundary) !void {
        try self.requireHealthy();
        if (turn_id == 0 or turn_id >= self.next_id) return error.InvalidBackgroundTurn;
        if (self.canonical) |owner| {
            try owner.requireWritable();
            const bytes = try readOptional(self.alloc, &self.dir.?, "admission.json");
            defer if (bytes) |value| self.alloc.free(value);
            const existing = if (bytes) |value| try std.json.parseFromSlice(RegisteredAdmission, self.alloc, value, .{}) else null;
            defer if (existing) |value| value.deinit();
            var value: RegisteredAdmission = .{ .turn_id = turn_id, .seq = base.seq, .selected = base.selected, .revision = base.revision, .close_tail = base.close_tail };
            if (existing) |previous| {
                if (previous.value.version != 1) return error.InvalidBackgroundAdmission;
                if (previous.value.turn_id == turn_id) value.changed_files = previous.value.changed_files;
            }
            try writeJson(self.alloc, &self.dir.?, "admission.json", value);
            try self.fault.reached(.admission_synced);
        }
    }

    /// Saved foregrounds persist only exact committed-handoff observations.
    /// No-save owners retain this ledger themselves; no filesystem inference.
    pub fn updateAdmissionChangedFiles(self: *Store, turn_id: TurnId, paths: []const []const u8) !void {
        try self.requireHealthy();
        const owner = self.canonical orelse return;
        try owner.requireWritable();
        const bytes = try readOptional(self.alloc, &self.dir.?, "admission.json") orelse return error.BackgroundAdmissionNotRegistered;
        defer self.alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(RegisteredAdmission, self.alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value.version != 1) return error.InvalidBackgroundAdmission;
        if (parsed.value.turn_id != turn_id) return error.BackgroundAdmissionNotRegistered;
        if (parsed.value.changed_files.len == paths.len) {
            const unchanged = for (parsed.value.changed_files, paths) |prior, next| {
                if (!std.mem.eql(u8, prior, next)) break false;
            } else true;
            if (unchanged) return;
        }
        parsed.value.changed_files = paths;
        try writeJson(self.alloc, &self.dir.?, "admission.json", parsed.value);
        try self.fault.reached(.admission_changes_synced);
    }

    /// Caller owns every string and the returned nonempty slice.
    pub fn admissionChangedFiles(self: *Store, turn_id: TurnId, alloc: Allocator) ![][]u8 {
        try self.requireHealthy();
        const dir = if (self.dir) |*value| value else return &.{};
        const bytes = try readOptional(alloc, dir, "admission.json") orelse return &.{};
        defer alloc.free(bytes);
        const parsed = try std.json.parseFromSlice(RegisteredAdmission, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value.version != 1) return error.InvalidBackgroundAdmission;
        if (parsed.value.turn_id != turn_id or parsed.value.changed_files.len == 0) return &.{};
        const paths = try alloc.alloc([]u8, parsed.value.changed_files.len);
        var filled: usize = 0;
        errdefer {
            for (paths[0..filled]) |path| alloc.free(path);
            alloc.free(paths);
        }
        for (parsed.value.changed_files, 0..) |path, index| {
            paths[index] = try alloc.dupe(u8, path);
            filled += 1;
        }
        return paths;
    }

    /// Keeps the active checkpoint intact.
    pub fn captureRecoveryAdmission(self: *Store, history: []const types.HistoryTurn, turn_id: TurnId) !AdmissionBoundary {
        try self.requireHealthy();
        if (turn_id == 0) return error.InvalidBackgroundTurn;
        const owner = self.canonical orelse {
            self.next_id = @max(self.next_id, try std.math.add(u64, turn_id, 1));
            return self.captureAdmission(history);
        };
        try owner.requireWritable();
        const checkpoint = owner.state.recovery_checkpoint orelse return error.InvalidBackgroundRecovery;
        if (checkpoint.turn_id != turn_id) return error.InvalidBackgroundRecovery;
        self.next_id = @max(self.next_id, try std.math.add(u64, turn_id, 1));
        var tree = try tree_mod.Tree.load(self.alloc, &owner.log.dir);
        defer tree.deinit();
        var registered: ?RegisteredAdmission = null;
        if (try readOptional(self.alloc, &self.dir.?, "admission.json")) |bytes| {
            defer self.alloc.free(bytes);
            const parsed = try std.json.parseFromSlice(RegisteredAdmission, self.alloc, bytes, .{});
            defer parsed.deinit();
            if (parsed.value.version != 1) return error.InvalidBackgroundAdmission;
            if (parsed.value.turn_id == turn_id) {
                registered = parsed.value;
                // Only fixed selection metadata escapes the parse arena.
                registered.?.changed_files = &.{};
            }
        }
        if (registered) |value| {
            if (value.selected > tree.doc.nodes.len or value.revision > tree.doc.revision) return error.InvalidBackgroundAdmission;
            tree.doc.selected = value.selected;
            tree.doc.close_tail = value.close_tail;
        } else if (owner.conversation_writer.turn_open) {
            var node_id = tree.doc.selected;
            while (node_id != 0) {
                const node = tree.doc.nodes[@intCast(node_id - 1)];
                var frame = try @import("session_event.zig").decodeConversationFrame(self.alloc, node.frame);
                defer frame.deinit();
                if (frame.value.event == .user) {
                    tree.doc.selected = node.parent_id;
                    tree.doc.close_tail = node.close_before;
                    break;
                }
                node_id = node.parent_id;
            } else return error.InvalidBackgroundAdmission;
        }
        const projection = try tree.selectedProjection(self.alloc, &owner.log.dir);
        errdefer self.alloc.free(projection.events);
        if (registered) |value| if (projection.seq != value.seq) return error.InvalidBackgroundAdmission;
        const copied = try log.loadBackgroundProjectionHistory(self.alloc, &owner.log.dir, projection.events);
        errdefer session.freeHistoryTurnSlice(self.alloc, copied);
        const sessions_dir = try io.dirRealpathAlloc(self.alloc, owner.log.dir.dir, "..");
        defer self.alloc.free(sessions_dir);
        try @import("session_store.zig").resolveSessionSnapshotLocators(self.alloc, copied, null, sessions_dir, owner.active_id);
        const base: AdmissionBoundary = .{ .history = copied, .events = projection.events, .seq = projection.seq, .selected = tree.doc.selected, .revision = tree.doc.revision, .close_tail = tree.doc.close_tail };
        if (registered == null) try self.registerAdmission(turn_id, &base);
        return base;
    }

    /// The prepare record is the commit decision. Once it is durable, recovery
    /// rolls forward even when no head change was necessary. Before it, all
    /// files are unreachable candidates and canonical recovery remains intact.
    pub fn detach(self: *Store, id: TurnId, request: []const u8, base: *const AdmissionBoundary, checkpoint: ?codec.RecoveryCheckpoint, changed_files: []const []const u8, current_history: HistorySnapshot) !*Stream {
        return self.detachInner(id, request, base, checkpoint, changed_files, current_history) catch |err| {
            if (self.failed) return error.BackgroundHandoffNeedsRecovery;
            return err;
        };
    }

    /// A post-decision failure fences every canonical writer before the sink
    /// mutex can be released. The host must stop this owner and reload; it may
    /// not admit another foreground or treat the old sink as unchanged.
    pub fn needsRecovery(self: *const Store) bool {
        return self.failed;
    }

    fn detachInner(self: *Store, id: TurnId, request: []const u8, base: *const AdmissionBoundary, checkpoint: ?codec.RecoveryCheckpoint, changed_files: []const []const u8, current_history: HistorySnapshot) !*Stream {
        try self.requireHealthy();
        if (id == 0 or id >= self.next_id or self.find(id) != null) return error.InvalidBackgroundTurn;
        const live_checkpoint: ?codec.RecoveryCheckpoint = checkpoint orelse if (self.canonical) |owner| owner.state.recovery_checkpoint else null;
        if (live_checkpoint) |value| if (value.turn_id != id) return error.InvalidBackgroundTurn;
        try self.streams.ensureUnusedCapacity(self.alloc, 1);
        const stream = try createStream(self.alloc, self.session_id, if (self.canonical) |owner| &owner.log.dir else null, self.dir);
        errdefer stream.deinit();
        stream.fault = self.fault;
        const files = try stream.arena.allocator().alloc([]const u8, changed_files.len);
        for (changed_files, 0..) |path, index| files[index] = try stream.arena.allocator().dupe(u8, path);
        stream.record = .{ .turn_id = id, .request = try stream.arena.allocator().dupe(u8, request), .host_continuation = if (live_checkpoint) |value| value.user.host_continuation else requestHostContinuation(current_history), .state = .prepared, .base_seq = base.seq, .base_selected = base.selected, .base_revision = base.revision, .base_close_tail = base.close_tail, .changed_files = files };
        var prepared = false;
        errdefer if (prepared) {
            self.failed = true;
            if (self.canonical) |owner| owner.conversation_writer.failure = error.SessionPersistenceUncertain;
        };
        if (self.canonical) |owner| {
            try owner.requireWritable();
            var name: [20]u8 = undefined;
            stream.dir = try io.openOrCreateVerifiedPrivateDir(&self.dir.?, try std.fmt.bufPrint(&name, "{d}", .{id}));
            try self.fault.reached(.turn_directory_synced);
            try io.durableReplaceVerified(self.alloc, &stream.dir.?, "base.jsonl", base.events);
            try self.fault.reached(.base_synced);
            const current = try readEvents(self.alloc, &owner.log.dir);
            defer self.alloc.free(current);
            try @import("session_user_meta.zig").copyUsers(self.alloc, &owner.log.dir, &stream.dir.?);
            try io.durableReplaceVerified(self.alloc, &stream.dir.?, "events.jsonl", current);
            try self.fault.reached(.stream_synced);
            const file = try tree_mod.open_events(&stream.dir.?, .read_write);
            stream.writer = log.ConversationWriter.init(self.alloc, file) catch |err| {
                file.close(io.getIo());
                return err;
            };
            stream.writer.?.meta_dir = stream.dir;
            if (live_checkpoint) |value| try stream.setRecoveryCheckpoint(value) else try stream.clearRecoveryCheckpoint();
            // Set before write: a post-rename sync error may have published it.
            prepared = true;
            try stream.save(stream.record, .prepared_synced);
            const changed = try restoreBase(self.alloc, &owner.log.dir, &stream.dir.?, stream.record, self.fault);
            try owner.installBackgroundBase(self.alloc, base.history, changed);
            var committed = stream.record;
            committed.state = .running;
            try stream.save(committed, .handoff_committed);
        } else {
            stream.memory_history = try session.dupeHistoryTurnSlice(self.alloc, current_history.turns);
            stream.memory_inherited = current_history.inherited;
            if (live_checkpoint) |value| try stream.setRecoveryCheckpoint(value);
            stream.record.state = .running;
        }
        self.streams.appendAssumeCapacity(stream);
        return stream;
    }

    pub fn finish(self: *Store, id: TurnId, outcome: Outcome, reply: []const u8, changed_files: []const []const u8) !void {
        try self.requireHealthy();
        const stream = self.find(id) orelse return error.BackgroundTurnNotFound;
        stream.record_mutex.lockUncancelable(io.getIo());
        defer stream.record_mutex.unlock(io.getIo());
        if (stream.record.state.outcome() != null) return;
        if (stream.record.state != .running) return error.InvalidBackgroundTurnState;
        var proposed = stream.record;
        proposed.state = switch (outcome) {
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
            .interrupted => .interrupted,
        };
        proposed.final_reply = try stream.arena.allocator().dupe(u8, reply);
        // Keep the existing owned ledger when the final cumulative set agrees.
        try stream.releaseInheritedHistory();
        try stream.saveWithChangedFiles(proposed, changed_files, .result_synced);
    }

    pub fn list(self: *const Store, alloc: Allocator) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const records = try arena.allocator().alloc(Record, self.streams.items.len);
        for (self.streams.items, 0..) |stream, index| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            records[index] = try copyRecord(arena.allocator(), stream.record);
        }
        @import("../shared/sort_utils.zig").sort(Record, records, {}, struct {
            fn less(_: void, a: Record, b: Record) bool {
                return a.turn_id < b.turn_id;
            }
        }.less);
        return .{ .arena = arena, .turns = records };
    }

    /// Looks up membership in the same record set exposed by list.
    pub fn contains(self: *const Store, id: TurnId) bool {
        return self.find(id) != null;
    }

    /// Call after terminal owner callbacks and usage side work have joined.
    /// Metadata/report attachment remains writable via transient directory leases.
    pub fn retireStream(self: *Store, id: TurnId) void {
        const stream = self.find(id) orelse return;
        stream.record_mutex.lockUncancelable(io.getIo());
        defer stream.record_mutex.unlock(io.getIo());
        if (stream.record.state.outcome() == null) return;
        stream.closeExecutionHandles();
        stream.dropSavedRecovery();
    }

    /// History is stored per root, but tool results and command artifacts are
    /// stored under the owning canonical session. The caller owns this lease.
    /// Opening detail must never redirect those handles to a turn directory.
    pub fn openDetailCapability(self: *const Store, alloc: Allocator) !?session_child_store.SessionChildCapability {
        const owner = self.canonical orelse return null;
        const path = try io.dirRealpathAlloc(alloc, owner.log.dir.dir, ".");
        defer alloc.free(path);
        return try session_child_store.SessionChildCapability.init(alloc, owner.log.dir.dir, path, .read_only);
    }

    /// Returns owned root history without copying the result record or checkpoint.
    pub fn loadHistory(self: *const Store, id: TurnId, alloc: Allocator) ![]types.HistoryTurn {
        const stream = self.find(id) orelse return error.BackgroundTurnNotFound;
        stream.record_mutex.lockUncancelable(io.getIo());
        defer stream.record_mutex.unlock(io.getIo());
        var lease = try stream.directoryLease();
        defer if (lease) |*value| value.deinit();
        return stream.readHistory(alloc, if (lease) |*value| value else null);
    }

    pub fn loadDetail(self: *Store, id: TurnId, alloc: Allocator) !Detail {
        const stream = self.find(id) orelse return error.BackgroundTurnNotFound;
        stream.record_mutex.lockUncancelable(io.getIo());
        defer stream.record_mutex.unlock(io.getIo());
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const records = try arena.allocator().alloc(Record, 1);
        records[0] = try copyRecord(arena.allocator(), stream.record);
        var lease = try stream.directoryLease();
        defer if (lease) |*value| value.deinit();
        const history = try stream.readHistory(alloc, if (lease) |*value| value else null);
        errdefer session.freeHistoryTurnSlice(alloc, history);
        const checkpoint = if (stream.retired and lease != null)
            try log.loadConversationRecoveryCheckpoint(alloc, &lease.?.dir, stream.stored_seq)
        else if (stream.recovery) |value| try value.dupe(alloc) else null;
        return .{ .alloc = alloc, .snapshot = .{ .arena = arena, .turns = records }, .history = history, .checkpoint = checkpoint };
    }

    pub fn hasPendingResults(self: *Store) !bool {
        try self.requireHealthy();
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.state.outcome() != null and stream.record.attachment == null) return true;
        }
        return false;
    }

    pub fn pendingReminders(self: *Store, alloc: Allocator) ![]types.PersistedSteering {
        try self.requireHealthy();
        var reminders: std.ArrayList(types.PersistedSteering) = .empty;
        errdefer {
            for (reminders.items) |reminder| types.freePersistedSteeringItem(alloc, reminder);
            reminders.deinit(alloc);
        }
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.state.outcome() == null or stream.record.attachment != null) continue;
            const reminder = try formatReminder(alloc, self.session_id, stream.record);
            errdefer types.freePersistedSteeringItem(alloc, reminder);
            try reminders.append(alloc, reminder);
        }
        return reminders.toOwnedSlice(alloc);
    }

    /// Called at admission, never to inject reports into an already running
    /// root. checkpoint must contain the exact reminders returned above. A
    /// provider request is forbidden until this method succeeds.
    pub fn attachPending(self: *Store, recipient_id: TurnId, checkpoint: codec.RecoveryCheckpoint) !void {
        try self.requireHealthy();
        if (recipient_id == 0 or checkpoint.turn_id != recipient_id) return error.InvalidBackgroundRecipient;
        var selected: usize = 0;
        // Validate the checkpoint's entire frozen set, not only records still
        // pending now. A result attached to an earlier recipient must never
        // slip through a selected==0 no-op and reach another model request.
        for (checkpoint.execution.steering) |actual| {
            const meta = actual.host_reminder orelse continue;
            if (meta.kind != .background_turn_result) continue;
            const result_id = try reminderTurnId(self.session_id, meta.id);
            const stream = self.find(result_id) orelse return error.InvalidBackgroundReminder;
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.state.outcome() == null) return error.InvalidBackgroundReminder;
            if (stream.record.attachment) |attachment| {
                if (attachment.recipient_turn_id != recipient_id) return error.BackgroundReminderRecipientMismatch;
            } else selected += 1;
            const expected = try formatReminder(self.alloc, self.session_id, stream.record);
            defer types.freePersistedSteeringItem(self.alloc, expected);
            if (!std.mem.eql(u8, meta.id, expected.host_reminder.?.id) or !std.mem.eql(u8, actual.text, expected.text)) return error.BackgroundReminderMismatch;
        }
        if (selected == 0) return;
        const recipient_stream = self.find(recipient_id);
        var copy = if (self.canonical != null and recipient_stream == null) try checkpoint.dupe(self.alloc) else null;
        defer if (copy) |*value| value.deinit(self.alloc);
        errdefer {
            self.failed = true;
            if (self.canonical) |owner| owner.conversation_writer.failure = error.SessionPersistenceUncertain;
        }
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.state.outcome() == null or stream.record.attachment != null) continue;
            const id = try reminderId(stream.arena.allocator(), self.session_id, stream.record.turn_id);
            if (findReminder(checkpoint.execution.steering, id) == null) continue;
            var proposed = stream.record;
            proposed.candidate_attachment = .{ .recipient_turn_id = recipient_id, .reminder_id = id };
            try stream.save(proposed, .attachment_prepared);
        }
        if (recipient_stream) |stream| {
            try stream.setRecoveryCheckpoint(checkpoint);
            if (stream.dir != null) try self.fault.reached(.recipient_synced);
        } else if (self.canonical) |owner| {
            try owner.requireWritable();
            try log.writeStrictRecoveryCheckpoint(self.alloc, &owner.log.dir, checkpoint, owner.conversation_writer.last_seq, self.fault.recovery_ops);
            try self.fault.reached(.recipient_synced);
            if (owner.state.recovery_checkpoint) |*prior| prior.deinit(self.alloc);
            owner.state.recovery_checkpoint = copy;
            copy = null;
        }
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.state.outcome() == null or stream.record.attachment != null) continue;
            const id = try reminderId(stream.arena.allocator(), self.session_id, stream.record.turn_id);
            var proposed = stream.record;
            if (findReminder(checkpoint.execution.steering, id) == null) continue;
            proposed.attachment = .{ .recipient_turn_id = recipient_id, .reminder_id = id };
            proposed.candidate_attachment = null;
            try stream.save(proposed, .attachment_synced);
        }
    }

    /// True while a result reserved for this recipient awaits its commit.
    pub fn hasUndeliveredAttachment(self: *const Store, recipient_id: TurnId) bool {
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            const attachment = stream.record.attachment orelse continue;
            if (!attachment.delivered and attachment.recipient_turn_id == recipient_id) return true;
        }
        return false;
    }

    /// The recipient durably committed `turn` (finished, interrupted, or a
    /// compaction prefix). Reminders it carries are now delivered. A failed
    /// write fences the store; resume derives delivery from that history.
    pub fn confirmDelivery(self: *Store, recipient_id: TurnId, turn: types.HistoryTurn) !void {
        try self.requireHealthy();
        const execution = switch (turn) {
            .assistant => |value| value.execution,
            .interrupted => |value| value.execution,
            .compacted_summary => return,
        };
        errdefer self.failed = true;
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            const attachment = stream.record.attachment orelse continue;
            if (attachment.delivered or attachment.recipient_turn_id != recipient_id) continue;
            if (findReminder(execution.steering, attachment.reminder_id) == null) continue;
            var proposed = stream.record;
            proposed.attachment.?.delivered = true;
            try stream.save(proposed, .delivery_synced);
        }
    }

    /// The recipient retired. Reports it never committed return to pending,
    /// except those its still-resumable recovery checkpoint carries.
    pub fn releaseUndelivered(self: *Store, recipient_id: TurnId, retained: ?codec.RecoveryCheckpoint) !void {
        try self.requireHealthy();
        errdefer self.failed = true;
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            const attachment = stream.record.attachment orelse continue;
            if (attachment.delivered or attachment.recipient_turn_id != recipient_id) continue;
            if (retained) |checkpoint| {
                if (checkpoint.turn_id == recipient_id and findReminder(checkpoint.execution.steering, attachment.reminder_id) != null) continue;
            }
            var proposed = stream.record;
            proposed.attachment = null;
            try stream.save(proposed, .attachment_released);
        }
    }

    /// Resume authority, before any root executes. Durable history of the
    /// claimed recipient delivers; the canonical recovery checkpoint keeps its
    /// recipient reserved; any other claim returns to pending. A background
    /// recipient's own checkpoint never reserves: it is not resumed.
    fn reconcileAttachments(self: *Store) !void {
        const owner = self.canonical orelse return;
        var canonical_history: ?[]types.HistoryTurn = null;
        defer if (canonical_history) |history| session.freeHistoryTurnSlice(self.alloc, history);
        for (self.streams.items) |stream| {
            if (stream.record.state.outcome() == null) continue;
            if (stream.record.attachment) |attachment| if (attachment.delivered) continue;
            const claimed: ?TurnId = if (stream.record.attachment) |value| value.recipient_turn_id else if (stream.record.candidate_attachment) |value| value.recipient_turn_id else null;
            const id = try reminderId(stream.arena.allocator(), self.session_id, stream.record.turn_id);
            var next: ?Attachment = null;
            var receipt: ?Stream.DirectoryLease = null;
            defer if (receipt) |*lease| lease.deinit();
            if (claimed) |recipient| {
                // Hydration may already have released canonical state.history.
                if (canonical_history == null) canonical_history = try log.loadBackgroundHistory(self.alloc, &owner.log.dir);
                if (historyHasReminder(canonical_history.?, id)) {
                    next = .{ .recipient_turn_id = recipient, .reminder_id = id, .delivered = true };
                } else if (self.find(recipient)) |other| {
                    if (try other.directoryLease()) |directory| {
                        receipt = directory;
                        const history = try log.loadBackgroundHistory(self.alloc, &receipt.?.dir);
                        defer session.freeHistoryTurnSlice(self.alloc, history);
                        if (historyHasReminder(history, id)) next = .{ .recipient_turn_id = recipient, .reminder_id = id, .delivered = true };
                    }
                }
            }
            if (next == null) if (owner.state.recovery_checkpoint) |checkpoint| {
                if (findReminder(checkpoint.execution.steering, id) != null) next = .{ .recipient_turn_id = checkpoint.turn_id, .reminder_id = id };
            };
            if (next == null and claimed == null) continue;
            if (next) |value| {
                // A prior post-rename sync error may have left a visible but
                // unsynced receipt. Make its directory durable before ack.
                if (value.delivered and receipt != null) try io.syncVerifiedDir(receipt.?.dir.dir) else try io.syncVerifiedDir(owner.log.dir.dir);
            }
            var proposed = stream.record;
            proposed.attachment = next;
            proposed.candidate_attachment = null;
            const boundary: Boundary = if (next) |value| (if (value.delivered) .delivery_synced else .attachment_synced) else .attachment_released;
            try stream.save(proposed, boundary);
        }
    }

    fn requireHealthy(self: *const Store) !void {
        if (self.failed) return error.SessionPersistenceUncertain;
    }

    fn find(self: *const Store, id: TurnId) ?*Stream {
        for (self.streams.items) |stream| {
            stream.record_mutex.lockUncancelable(io.getIo());
            defer stream.record_mutex.unlock(io.getIo());
            if (stream.record.turn_id == id) return stream;
        }
        return null;
    }
};

/// Must run under the ONE canonical writer lock, before compaction, recovery
/// classification, or hydration. Merely comparing tree revisions is not a
/// transaction decision: the common recovery-only detach changes no head.
pub fn recoverHandoffs(alloc: Allocator, canonical: *io.VerifiedDir) !void {
    var background = openDirectory(canonical, "background") catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer background.close();
    var turns = openDirectory(&background, "turns") catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer turns.close();
    var iterator = turns.dir.iterate();
    while (try iterator.next(io.getIo())) |entry| {
        if (entry.kind != .directory) continue;
        const id = std.fmt.parseInt(TurnId, entry.name, 10) catch continue;
        var dir = try openDirectory(&turns, entry.name);
        defer dir.close();
        const bytes = try readOptional(alloc, &dir, "record.json") orelse continue;
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(Record, alloc, bytes, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try validateRecord(parsed.value, id);
        if (parsed.value.state != .prepared) continue;
        _ = try restoreBase(alloc, canonical, &dir, parsed.value, .{});
        parsed.value.state = .running;
        // Without a prior record, inline references from earlier branch
        // builds move to the sidecar instead of being dropped.
        try writeRecord(alloc, &dir, parsed.value, null);
    }
}

fn restoreBase(alloc: Allocator, canonical: *io.VerifiedDir, stream: *io.VerifiedDir, record: Record, fault: FaultHook) !bool {
    const base = try readRequired(alloc, stream, "base.jsonl");
    defer alloc.free(base);
    const current = try readEvents(alloc, canonical);
    defer alloc.free(current);
    const changed = !std.mem.eql(u8, base, current);
    if (changed) {
        var tree = try tree_mod.Tree.load(alloc, canonical);
        defer tree.deinit();
        if (record.base_selected > tree.doc.nodes.len) return error.InvalidBackgroundBase;
        // A navigation-selected partial node can be a valid closed admission
        // only because its projection synthesizes a closure. Restore that
        // exact policy, never the detached live tail's later policy.
        tree.doc.selected = record.base_selected;
        tree.doc.close_tail = record.base_close_tail;
        var hook = fault;
        tree.publication_hook = .{ .context = &hook, .callback = FaultHook.treeBoundary };
        var publication = try tree.prepare(alloc, canonical);
        defer publication.deinit();
        try publication.commit(alloc);
    }
    try log.writeStrictRecoveryCheckpoint(alloc, canonical, null, record.base_seq, fault.recovery_ops);
    try fault.reached(.canonical_recovery_cleared);
    return changed;
}

fn requestHostContinuation(history: HistorySnapshot) bool {
    for (history.turns, 0..) |turn, index| {
        if (index >= history.inherited.start and index - history.inherited.start < history.inherited.count) continue;
        switch (turn) {
            .assistant => |value| return value.user.host_continuation,
            .interrupted => |value| return value.user.host_continuation,
            .compacted_summary => {},
        }
    }
    return false;
}

fn createStream(alloc: Allocator, session_id: []const u8, artifacts: ?*io.VerifiedDir, turns_dir: ?io.VerifiedDir) !*Stream {
    const stream = try alloc.create(Stream);
    stream.* = .{ .alloc = alloc, .arena = std.heap.ArenaAllocator.init(alloc), .record = undefined, .session_id = session_id, .artifacts = artifacts, .turns_dir = turns_dir };
    return stream;
}

fn validateRecord(record: Record, id: TurnId) !void {
    if (record.version != 1 or record.turn_id != id or id == 0) return error.InvalidBackgroundRegistry;
    if (record.attachment != null and record.state.outcome() == null) return error.InvalidBackgroundRegistry;
    if (record.attachment) |attachment| if (attachment.recipient_turn_id == 0 or attachment.reminder_id.len == 0) return error.InvalidBackgroundRegistry;
    if (record.candidate_attachment) |attachment| if (attachment.recipient_turn_id == 0 or attachment.reminder_id.len == 0) return error.InvalidBackgroundRegistry;
}

fn copyRecord(alloc: Allocator, record: Record) !Record {
    var copy = record;
    copy.request = try alloc.dupe(u8, record.request);
    copy.final_reply = try alloc.dupe(u8, record.final_reply);
    const files = try alloc.alloc([]const u8, record.changed_files.len);
    for (record.changed_files, 0..) |path, index| files[index] = try alloc.dupe(u8, path);
    copy.changed_files = files;
    if (record.attachment) |attachment| copy.attachment = .{ .recipient_turn_id = attachment.recipient_turn_id, .reminder_id = try alloc.dupe(u8, attachment.reminder_id), .delivered = attachment.delivered };
    if (record.candidate_attachment) |attachment| copy.candidate_attachment = .{ .recipient_turn_id = attachment.recipient_turn_id, .reminder_id = try alloc.dupe(u8, attachment.reminder_id) };
    return copy;
}

fn reminderId(alloc: Allocator, session_id: []const u8, id: TurnId) ![]u8 {
    return std.fmt.allocPrint(alloc, "background:{s}:{d}:1", .{ session_id, id });
}

fn samePaths(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

fn reminderTurnId(session_id: []const u8, id: []const u8) !TurnId {
    const prefix = "background:";
    if (!std.mem.startsWith(u8, id, prefix)) return error.InvalidBackgroundReminder;
    const rest = id[prefix.len..];
    if (rest.len <= session_id.len or !std.mem.eql(u8, rest[0..session_id.len], session_id) or rest[session_id.len] != ':') return error.InvalidBackgroundReminder;
    const serial = rest[session_id.len + 1 ..];
    if (serial.len <= 2 or !std.mem.endsWith(u8, serial, ":1")) return error.InvalidBackgroundReminder;
    const digits = serial[0 .. serial.len - 2];
    if (digits[0] == '0') return error.InvalidBackgroundReminder;
    for (digits) |digit| if (digit < '0' or digit > '9') return error.InvalidBackgroundReminder;
    return std.fmt.parseInt(TurnId, digits, 10) catch return error.InvalidBackgroundReminder;
}

fn formatReminder(alloc: Allocator, session_id: []const u8, record: Record) !types.PersistedSteering {
    const outcome = record.state.outcome().?;
    const id = try reminderId(alloc, session_id, record.turn_id);
    errdefer alloc.free(id);
    const body = try encodeJson(alloc, .{ .turn_id = record.turn_id, .request = record.request, .outcome = outcome, .final_reply = record.final_reply, .changed_files = record.changed_files });
    defer alloc.free(body);
    const text = try std.mem.concat(alloc, u8, &.{ types.host_reminder_open, result_scope_note, body, types.host_reminder_close });
    return .{ .text = text, .after_tool_step_count = 0, .host_reminder = .{ .kind = .background_turn_result, .id = id } };
}

fn findReminder(steering: []const types.PersistedSteering, id: []const u8) ?types.PersistedSteering {
    for (steering) |entry| if (entry.host_reminder) |meta| {
        if (meta.kind == .background_turn_result and std.mem.eql(u8, meta.id, id)) return entry;
    };
    return null;
}

fn historyHasReminder(history: []const types.HistoryTurn, id: []const u8) bool {
    for (history) |turn| {
        const execution = switch (turn) {
            .assistant => |value| value.execution,
            .interrupted => |value| value.execution,
            .compacted_summary => continue,
        };
        if (findReminder(execution.steering, id) != null) return true;
    }
    return false;
}

fn openDirectory(parent: *io.VerifiedDir, name: []const u8) !io.VerifiedDir {
    return .{ .dir = try parent.dir.openDir(io.getIo(), name, .{ .iterate = true, .follow_symlinks = false }) };
}

fn readOptional(alloc: Allocator, dir: *io.VerifiedDir, name: []const u8) !?[]u8 {
    return readRequired(alloc, dir, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn readRequired(alloc: Allocator, dir: *io.VerifiedDir, name: []const u8) ![]u8 {
    var file = try io.openExistingRegularFile(dir.dir, name, .read_only);
    defer file.close(io.getIo());
    return io.readFileToEnd(alloc, &file, max_bytes);
}

fn readEvents(alloc: Allocator, dir: *io.VerifiedDir) ![]u8 {
    var file = try tree_mod.open_events(dir, .read_only);
    defer file.close(io.getIo());
    return io.readFileToEnd(alloc, &file, max_bytes);
}

fn encodeJson(alloc: Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn writeJson(alloc: Allocator, dir: *io.VerifiedDir, name: []const u8, value: anytype) !void {
    const bytes = try encodeJson(alloc, value);
    defer alloc.free(bytes);
    if (bytes.len > max_bytes) return error.BackgroundRecordTooLarge;
    try io.durableReplaceVerified(alloc, dir, name, bytes);
}

const TestRoot = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    root: log.Root,

    fn init() !TestRoot {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io.getIo(), "home", io.private_dir_permissions);
        const home = try io.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        return .{ .tmp = tmp, .home = home, .root = try log.Root.initFromHome(alloc, home, .writable) };
    }

    fn deinit(self: *TestRoot) void {
        self.root.deinit(std.testing.allocator);
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn start(self: *TestRoot) !log.LoadedWritableSession {
        return self.root.startConversationSession(std.testing.allocator, .{
            .id = @constCast("background-test"),
            .origin_workspace_root = @constCast("/tmp/background-test"),
            .workspace_root = @constCast("/tmp/background-test"),
            .created_at_ms = 10,
            .updated_at_ms = 10,
            .conversation_language = session.ConversationLanguage.literal("en"),
            .preferences = .{ .model = @constCast("test/model"), .effort = types.ReasoningEffort.literal("high"), .fast_mode = false },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        }, .{});
    }

    fn reopen(self: *TestRoot) !log.LoadedWritableSession {
        return self.root.resumeForWrite(std.testing.allocator, "background-test", .{});
    }
};

const TestFault = struct {
    target: Boundary,
    reached: bool = false,

    fn inject(context: ?*anyopaque, point: Boundary) !void {
        const self: *TestFault = @ptrCast(@alignCast(context.?));
        if (point == self.target) {
            self.reached = true;
            return error.SimulatedCrash;
        }
    }

    fn hook(self: *TestFault) FaultHook {
        return .{ .context = self, .callback = inject };
    }
};

fn testCheckpoint(id: TurnId) codec.RecoveryCheckpoint {
    return .{
        .turn_id = id,
        .user = .{ .text = @constCast("original background request") },
        .assistant_source = @constCast("private partial answer"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
}

test "background turn no-save streams retain independent checkpoints and frozen admission results" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, null, "ephemeral");
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    var copied = try base.dupe(alloc);
    defer copied.deinit(alloc);
    const first = try store.nextTurnId();
    const second = try store.nextTurnId();
    const a = try store.detach(first, "request A", &base, testCheckpoint(first), &.{}, .{});
    const b = try store.detach(second, "request B", &copied, testCheckpoint(second), &.{}, .{});
    try std.testing.expect(a != b);
    try store.finish(first, .completed, "final A", &.{"a.zig"});
    const frozen = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, frozen);
    try std.testing.expectEqual(@as(usize, 1), frozen.len);
    try store.finish(second, .failed, "failure B", &.{"b.zig"});
    var recipient = testCheckpoint(try store.nextTurnId());
    recipient.execution.steering = frozen;
    try store.attachPending(recipient.turn_id, recipient);
    const remaining = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expect(std.mem.find(u8, remaining[0].text, "failure B") != null);
    try std.testing.expectEqual(types.HostReminderKind.background_turn_result, remaining[0].host_reminder.?.kind);
    var detail = try store.loadDetail(first, alloc);
    defer detail.deinit();
    try std.testing.expectEqualStrings("request A", detail.snapshot.turns[0].request);
    try std.testing.expectEqualStrings("a.zig", detail.snapshot.turns[0].changed_files[0]);
    try std.testing.expectEqual(first, detail.checkpoint.?.turn_id);
    try std.testing.expect(store.dir == null);
}

test "background turn admission never reuses a root turn id saved by another process" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, null, "ephemeral");
    defer store.deinit();
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("seed"), .root_turn_id = 4 }, .assistant = @constCast("done") } },
        .{ .compacted_summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 } },
    };
    var base = try store.captureAdmission(&history);
    defer base.deinit(alloc);
    try std.testing.expectEqual(@as(TurnId, 5), try store.nextTurnId());
}

test "background turn handoff recovers every durable publication boundary without truncating readers" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const boundaries = [_]Boundary{ .turn_directory_synced, .base_synced, .stream_synced, .checkpoint_synced, .prepared_synced, .tree_events_synced, .tree_graph_synced, .tree_metadata_synced, .head_synced, .canonical_recovery_cleared, .handoff_committed };
    for ([_]bool{ false, true }) |compacted| for (boundaries) |point| {
        const tree_point = point == .tree_events_synced or point == .tree_graph_synced or point == .tree_metadata_synced or point == .head_synced;
        if (!compacted and tree_point) continue;
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        const before = try session.makeAssistantTurn(alloc, "committed request", "committed answer");
        defer session.freeHistoryTurn(alloc, before);
        const decided = point == .prepared_synced or tree_point or point == .canonical_recovery_cleared or point == .handoff_committed;
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            try loaded.conversation_writer.appendHistoryTurn(alloc, 20, before);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{before});
            defer base.deinit(alloc);
            if (compacted) {
                _ = try loaded.commitContextCompaction(alloc, .{ .summary = @constCast("compacted private partial"), .removed_turn_count = 1, .compaction_count = 1 }, .{ .user = .{ .text = @constCast("original background request") }, .assistant = @constCast("") }, null, 30);
            }
            const checkpoint = testCheckpoint(id);
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 31);
            var pinned = try tree_mod.pin_events(&loaded.log.dir, .read_only);
            defer pinned.file.close(io.getIo());
            const old_bytes = try io.readFileToEnd(alloc, &pinned.file, max_bytes);
            defer alloc.free(old_bytes);
            const lock_handle = loaded.log.writer_lock.?.file.handle;
            var fault = TestFault{ .target = point };
            store.fault = fault.hook();
            try std.testing.expectError(if (decided) error.BackgroundHandoffNeedsRecovery else error.SimulatedCrash, store.detach(id, "original background request", &base, checkpoint, &.{"before-handoff.zig"}, .{}));
            try std.testing.expectEqual(decided, store.needsRecovery());
            if (decided) {
                try std.testing.expectError(error.SessionPersistenceUncertain, loaded.requireWritable());
                try std.testing.expectError(error.SessionPersistenceUncertain, store.nextTurnId());
            } else try loaded.requireWritable();
            try std.testing.expect(fault.reached);
            try std.testing.expectEqual(lock_handle, loaded.log.writer_lock.?.file.handle);
            const retained = try alloc.alloc(u8, old_bytes.len);
            defer alloc.free(retained);
            try std.testing.expectEqual(old_bytes.len, try pinned.file.readPositionalAll(io.getIo(), retained, 0));
            try std.testing.expectEqualStrings(old_bytes, retained);
        }
        {
            var resumed = try fixture.reopen();
            defer resumed.deinit(alloc);
            var store = try Store.init(alloc, &resumed, resumed.active_id);
            defer store.deinit();
            var snapshot = try store.list(alloc);
            defer snapshot.deinit();
            try std.testing.expectEqual(@as(usize, if (decided) 1 else 0), snapshot.turns.len);
            if (decided) {
                try std.testing.expect(resumed.state.recovery_checkpoint == null);
                try std.testing.expectEqual(@as(usize, 1), resumed.state.history.len);
                try std.testing.expectEqualStrings("committed request", resumed.state.history[0].assistant.user.text);
                try std.testing.expectEqual(State.interrupted, snapshot.turns[0].state);
                try std.testing.expectEqualStrings("before-handoff.zig", snapshot.turns[0].changed_files[0]);
                var detail = try store.loadDetail(1, alloc);
                defer detail.deinit();
                try std.testing.expectEqualStrings("private partial answer", detail.checkpoint.?.assistant_source);
            } else try std.testing.expect(resumed.state.recovery_checkpoint != null);
        }
        // A second writable resume must neither restart tools nor create a
        // second interruption record/result for the same stable turn ID.
        var repeated = try fixture.reopen();
        defer repeated.deinit(alloc);
        var repeated_store = try Store.init(alloc, &repeated, repeated.active_id);
        defer repeated_store.deinit();
        const pending = try repeated_store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        try std.testing.expectEqual(@as(usize, if (decided) 1 else 0), pending.len);
    };
}

test "background turn result attachment survives every delivery boundary and detached recipients" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |detached_recipient| for ([_]Boundary{ .result_synced, .attachment_prepared, .recipient_synced, .attachment_synced }) |point| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            const stream = try store.detach(id, "finish me", &base, testCheckpoint(id), &.{}, .{});
            var fault = TestFault{ .target = point };
            if (point == .result_synced) {
                stream.fault = fault.hook();
                try std.testing.expectError(error.SimulatedCrash, store.finish(id, .completed, "durable final", &.{"changed.zig"}));
            } else {
                try store.finish(id, .completed, "durable final", &.{"changed.zig"});
                const reminders = try store.pendingReminders(alloc);
                defer types.freePersistedSteering(alloc, reminders);
                const recipient_id = try store.nextTurnId();
                if (detached_recipient) _ = try store.detach(recipient_id, "report recipient", &base, null, &.{}, .{});
                var checkpoint = testCheckpoint(recipient_id);
                checkpoint.user.host_continuation = true;
                checkpoint.execution.steering = reminders;
                store.fault = fault.hook();
                stream.fault = fault.hook();
                try std.testing.expectError(error.SimulatedCrash, store.attachPending(recipient_id, checkpoint));
            }
            try std.testing.expect(fault.reached);
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        var snapshot = try store.list(alloc);
        defer snapshot.deinit();
        try std.testing.expectEqual(State.completed, snapshot.turns[0].state);
        try std.testing.expectEqualStrings("durable final", snapshot.turns[0].final_reply);
        try std.testing.expectEqualStrings("changed.zig", snapshot.turns[0].changed_files[0]);
        // Only the canonical foreground recovery checkpoint keeps a reserved
        // recipient across resume. A detached recipient was live at exit and
        // becomes interrupted without committing it, so the result returns.
        const reserved = !detached_recipient and (point == .recipient_synced or point == .attachment_synced);
        try std.testing.expectEqual(reserved, snapshot.turns[0].attachment != null);
        try std.testing.expect(snapshot.turns[0].candidate_attachment == null);
        if (reserved) {
            try std.testing.expectEqual(@as(u64, 2), snapshot.turns[0].attachment.?.recipient_turn_id);
            try std.testing.expect(!snapshot.turns[0].attachment.?.delivered);
            try std.testing.expectEqual(@as(u64, 2), resumed.state.recovery_checkpoint.?.turn_id);
            try std.testing.expect(resumed.state.recovery_checkpoint.?.user.host_continuation);
            try std.testing.expectEqual(types.HostReminderKind.background_turn_result, resumed.state.recovery_checkpoint.?.execution.steering[0].host_reminder.?.kind);
        } else if (detached_recipient and point != .result_synced) {
            try std.testing.expect(resumed.state.recovery_checkpoint == null);
            var recipient_detail = try store.loadDetail(2, alloc);
            defer recipient_detail.deinit();
            try std.testing.expectEqual(State.interrupted, recipient_detail.snapshot.turns[0].state);
        }
        const pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        const returned = for (pending) |reminder| {
            if (std.mem.eql(u8, reminder.host_reminder.?.id, "background:background-test:1:1")) break true;
        } else false;
        try std.testing.expectEqual(!reserved, returned);
    };
}

test "background turn strict admission rejects oversized checkpoints without consuming result" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var loaded = try fixture.start();
    defer loaded.deinit(alloc);
    var store = try Store.init(alloc, &loaded, loaded.active_id);
    defer store.deinit();
    const id = try store.nextTurnId();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    _ = try store.detach(id, "result", &base, null, &.{}, .{});
    try store.finish(id, .cancelled, "cancelled result", &.{});
    const pending = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, pending);
    const oversized = try alloc.alloc(u8, codec.max_recovery_checkpoint_bytes);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    var checkpoint = testCheckpoint(try store.nextTurnId());
    checkpoint.assistant_source = oversized;
    checkpoint.execution.steering = pending;
    try std.testing.expectError(error.RecoveryCheckpointTooLarge, store.attachPending(checkpoint.turn_id, checkpoint));
    try std.testing.expect(store.streams.items[0].record.attachment == null);
    try std.testing.expect(loaded.state.recovery_checkpoint == null);
    const disk = try log.loadConversationRecoveryCheckpoint(alloc, &loaded.log.dir, loaded.conversation_writer.last_seq);
    try std.testing.expect(disk == null);
}

test "background turn stream checkpoint history usage changes and namespace boundaries are durable" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]Boundary{ .background_namespace_synced, .namespace_synced, .turn_id_synced, .checkpoint_synced, .history_synced, .usage_synced, .changes_synced }) |point| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var fault = TestFault{ .target = point };
            if (point == .background_namespace_synced or point == .namespace_synced) {
                try std.testing.expectError(error.SimulatedCrash, Store.initWithFault(alloc, &loaded, loaded.active_id, fault.hook()));
            } else {
                var store = try Store.init(alloc, &loaded, loaded.active_id);
                defer store.deinit();
                if (point == .turn_id_synced) {
                    store.fault = fault.hook();
                    try std.testing.expectError(error.SimulatedCrash, store.nextTurnId());
                } else {
                    const id = try store.nextTurnId();
                    var base = try store.captureAdmission(&.{});
                    defer base.deinit(alloc);
                    const stream = try store.detach(id, "interrupted stream", &base, null, &.{}, .{});
                    stream.fault = fault.hook();
                    switch (point) {
                        .checkpoint_synced => try std.testing.expectError(error.SimulatedCrash, stream.setRecoveryCheckpoint(testCheckpoint(id))),
                        .history_synced => {
                            const turn = try session.makeAssistantTurn(alloc, "interrupted stream", "stream answer");
                            defer session.freeHistoryTurn(alloc, turn);
                            try std.testing.expectError(error.SimulatedCrash, stream.appendFinishedPrompt(.{ .turn = turn }));
                        },
                        .usage_synced => {
                            var ledger = usage.Usage.initFresh();
                            defer ledger.deinit(alloc);
                            var snapshot = try ledger.snapshot(alloc);
                            defer snapshot.deinit(alloc);
                            try std.testing.expectError(error.SimulatedCrash, stream.persistUsageCheckpoint(snapshot));
                        },
                        .changes_synced => try std.testing.expectError(error.SimulatedCrash, stream.updateChangedFiles(&.{"observed.zig"})),
                        else => unreachable,
                    }
                }
            }
            try std.testing.expect(fault.reached);
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        if (point == .turn_id_synced) try std.testing.expectEqual(@as(u64, 2), try store.nextTurnId());
        if (point == .background_namespace_synced or point == .namespace_synced or point == .turn_id_synced) continue;
        var detail = try store.loadDetail(1, alloc);
        defer detail.deinit();
        try std.testing.expectEqual(State.interrupted, detail.snapshot.turns[0].state);
        try std.testing.expectEqual(@as(usize, 0), resumed.state.history.len);
        switch (point) {
            .checkpoint_synced => try std.testing.expectEqualStrings("private partial answer", detail.checkpoint.?.assistant_source),
            .history_synced => try std.testing.expectEqualStrings("stream answer", detail.history[0].assistant.assistant),
            .changes_synced => try std.testing.expectEqualStrings("observed.zig", detail.snapshot.turns[0].changed_files[0]),
            .usage_synced => {
                var dir = try openDirectory(&store.dir.?, "1");
                defer dir.close();
                const bytes = try readRequired(alloc, &dir, usage_sidecar.sidecar_file);
                defer alloc.free(bytes);
                try std.testing.expect(bytes.len > 0);
            },
            else => unreachable,
        }
    }
}

test "background turn strict recipient propagates pre and post rename failures without false acknowledgement" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const ReplaceFault = struct {
        after_rename: bool,

        fn syncFile(context: ?*anyopaque, file: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (!self.after_rename) return error.InjectedSyncFailure;
            try io.syncFile(file);
        }

        fn syncDir(context: ?*anyopaque, dir: std.Io.Dir) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.after_rename) return error.InjectedSyncFailure;
            try io.syncVerifiedDir(dir);
        }
    };
    for ([_]bool{ false, true }) |after_rename| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            _ = try store.detach(id, "durable result", &base, null, &.{}, .{});
            try store.finish(id, .completed, "done", &.{});
            const pending = try store.pendingReminders(alloc);
            defer types.freePersistedSteering(alloc, pending);
            var checkpoint = testCheckpoint(try store.nextTurnId());
            checkpoint.execution.steering = pending;
            var fault = ReplaceFault{ .after_rename = after_rename };
            store.fault.recovery_ops = .{ .ctx = &fault, .sync_file = ReplaceFault.syncFile, .sync_dir = ReplaceFault.syncDir };
            try std.testing.expectError(if (after_rename) error.DurableReplacePostRenameFailed else error.DurableReplacePreRenameFailed, store.attachPending(checkpoint.turn_id, checkpoint));
            try std.testing.expect(store.streams.items[0].record.attachment == null);
            try std.testing.expect(loaded.state.recovery_checkpoint == null);
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        try std.testing.expectEqual(after_rename, store.streams.items[0].record.attachment != null);
        const pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        try std.testing.expectEqual(@as(usize, if (after_rename) 0 else 1), pending.len);
    }
}

test "background turn completed history deduplicates a recipient after checkpoint cleanup" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const id = try store.nextTurnId();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        _ = try store.detach(id, "durable result", &base, null, &.{}, .{});
        try store.finish(id, .completed, "reported result", &.{});
        const pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        var checkpoint = testCheckpoint(try store.nextTurnId());
        checkpoint.execution.steering = pending;
        var fault = TestFault{ .target = .recipient_synced };
        store.fault = fault.hook();
        try std.testing.expectError(error.SimulatedCrash, store.attachPending(checkpoint.turn_id, checkpoint));
    }
    var resumed = try fixture.reopen();
    var resumed_owned = true;
    defer if (resumed_owned) resumed.deinit(alloc);
    var checkpoint = try resumed.state.recovery_checkpoint.?.dupe(alloc);
    defer checkpoint.deinit(alloc);
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = checkpoint.user, .assistant = @constCast("reported to user"), .execution = checkpoint.execution } };
    _ = try resumed.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = session.ConversationLanguage.literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 40);
    // Writable-session hydration is intentionally separate from the live
    // runtime projection; reopen so this assertion uses actual durable history.
    resumed.deinit(alloc);
    resumed_owned = false;
    resumed = try fixture.reopen();
    resumed_owned = true;
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    const pending = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, pending);
    try std.testing.expectEqual(@as(usize, 0), pending.len);
    try std.testing.expectEqual(@as(u64, 2), store.streams.items[0].record.attachment.?.recipient_turn_id);
}

test "background turn existing tree compaction restores preturn selection and retains the detached branch" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var loaded = try fixture.start();
    defer loaded.deinit(alloc);
    const before = try session.makeAssistantTurn(alloc, "prior request", "prior reply");
    defer session.freeHistoryTurn(alloc, before);
    try loaded.conversation_writer.appendHistoryTurn(alloc, 20, before);
    try loaded.setTreeLabel(alloc, 1, "prior branch");
    var store = try Store.init(alloc, &loaded, loaded.active_id);
    defer store.deinit();
    const id = try store.nextTurnId();
    var base = try store.captureAdmission(&.{before});
    defer base.deinit(alloc);
    try std.testing.expect(base.revision != 0);
    _ = try loaded.commitContextCompaction(alloc, .{ .summary = @constCast("partial compacted execution"), .removed_turn_count = 1, .compaction_count = 1 }, .{ .user = .{ .text = @constCast("background request") }, .assistant = @constCast("") }, null, 30);
    var pinned = try tree_mod.pin_events(&loaded.log.dir, .read_only);
    defer pinned.file.close(io.getIo());
    const old_bytes = try io.readFileToEnd(alloc, &pinned.file, max_bytes);
    defer alloc.free(old_bytes);
    _ = try store.detach(id, "background request", &base, testCheckpoint(id), &.{}, .{});
    var tree = try tree_mod.Tree.load(alloc, &loaded.log.dir);
    defer tree.deinit();
    try std.testing.expectEqual(base.selected, tree.doc.selected);
    try std.testing.expect(tree.doc.nodes.len > base.selected);
    try std.testing.expectEqualStrings("prior branch", tree.doc.nodes[0].label.?);
    try std.testing.expect(loaded.conversation_writer.tree_revision > base.revision);
    const restored = try readEvents(alloc, &loaded.log.dir);
    defer alloc.free(restored);
    try std.testing.expectEqualStrings(base.events, restored);
    try std.testing.expectEqual(@as(u64, old_bytes.len), try pinned.file.length(io.getIo()));
}

test "background turn independent tool cursors steering and final batches never enter foreground" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var loaded = try fixture.start();
    defer loaded.deinit(alloc);
    var store = try Store.init(alloc, &loaded, loaded.active_id);
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    for ([_][]const u8{ "first", "second" }) |name| {
        const id = try store.nextTurnId();
        var calls = [_]types.ToolCall{.{ .id = "same-local-call-id", .name = "read", .arguments_json = "{}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("same-local-call-id"), .tool_name = @constCast("read"), .status = .success, .output = @constCast(name), .output_handle = @constCast("result-read.txt"), .output_bytes = name.len, .stored_output_bytes = name.len }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var steering = [_]types.PersistedSteering{.{ .text = @constCast(name), .assistant_prefix = @constCast("before steering"), .after_tool_step_count = 1 }};
        var checkpoint = testCheckpoint(id);
        checkpoint.execution = .{ .tool_steps = &steps, .steering = &steering };
        const stream = try store.detach(id, name, &base, checkpoint, &.{}, .{});
        try stream.appendFinishedPrompt(.{ .turn = .{ .assistant = .{ .user = checkpoint.user, .assistant = @constCast(name), .execution = checkpoint.execution } } });
        try store.finish(id, .completed, name, &.{});
        var detail = try store.loadDetail(id, alloc);
        defer detail.deinit();
        try std.testing.expect(detail.checkpoint == null);
        try std.testing.expectEqual(@as(usize, 1), detail.history.len);
        const execution = detail.history[0].assistant.execution;
        try std.testing.expectEqualStrings("same-local-call-id", execution.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings(name, execution.tool_steps[0].tool_results[0].output);
        try std.testing.expectEqualStrings(name, execution.steering[0].text);
        try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
    }
    const foreground = try readEvents(alloc, &loaded.log.dir);
    defer alloc.free(foreground);
    try std.testing.expectEqual(@as(usize, 0), foreground.len);
    try std.testing.expectEqual(@as(u64, 0), loaded.conversation_writer.last_seq);
}

test "background turn checkpoint deletion is durable before its fault boundary" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const id = try store.nextTurnId();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        const stream = try store.detach(id, "request", &base, testCheckpoint(id), &.{}, .{});
        var fault = TestFault{ .target = .checkpoint_synced };
        stream.fault = fault.hook();
        try std.testing.expectError(error.SimulatedCrash, stream.clearRecoveryCheckpoint());
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    var detail = try store.loadDetail(1, alloc);
    defer detail.deinit();
    try std.testing.expect(detail.checkpoint == null);
    try std.testing.expectEqual(State.interrupted, detail.snapshot.turns[0].state);
}

fn expectPinnedUnchanged(file: std.Io.File, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, expected.len), try file.length(io.getIo()));
    const bytes = try alloc.alloc(u8, expected.len);
    defer alloc.free(bytes);
    try std.testing.expectEqual(expected.len, try file.readPositionalAll(io.getIo(), bytes, 0));
    try std.testing.expectEqualStrings(expected, bytes);
}

test "background turn partial navigation closure survives compaction handoff and posthead crash" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |crash_after_head| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        var admission_pin: ?tree_mod.PinnedEvents = null;
        defer if (admission_pin) |pin| pin.file.close(io.getIo());
        var compacted_pin: ?tree_mod.PinnedEvents = null;
        defer if (compacted_pin) |pin| pin.file.close(io.getIo());
        var admission_bytes: ?[]u8 = null;
        defer if (admission_bytes) |bytes| alloc.free(bytes);
        var compacted_bytes: ?[]u8 = null;
        defer if (compacted_bytes) |bytes| alloc.free(bytes);
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var calls = [_]types.ToolCall{.{ .id = "partial-call", .name = "read_file", .arguments_json = "{}" }};
            var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("partial-call"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("ok"), .output_handle = @constCast("result-read_file.txt"), .output_bytes = 2, .stored_output_bytes = 2 }};
            var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
            try loaded.conversation_writer.appendHistoryTurn(alloc, 20, .{ .assistant = .{ .user = .{ .text = @constCast("navigation source") }, .assistant = @constCast("original answer"), .execution = .{ .tool_steps = &steps } } });
            var prepared = try loaded.prepareTreeNavigation(alloc, 2);
            defer prepared.deinit(alloc);
            var navigation = try loaded.commitTreeNavigation(alloc, &prepared);
            defer navigation.deinit(alloc);
            try std.testing.expect(!loaded.conversation_writer.turn_open);
            admission_pin = try tree_mod.pin_events(&loaded.log.dir, .read_only);
            admission_bytes = try io.readFileToEnd(alloc, &admission_pin.?.file, max_bytes);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(loaded.state.history);
            defer base.deinit(alloc);
            try std.testing.expect(base.close_tail);
            try store.registerAdmission(id, &base);
            _ = try loaded.commitContextCompaction(alloc, .{ .summary = @constCast("private compacted root"), .removed_turn_count = 1, .compaction_count = 1 }, .{ .user = .{ .text = @constCast("new background root") }, .assistant = @constCast("") }, null, 30);
            compacted_pin = try tree_mod.pin_events(&loaded.log.dir, .read_only);
            compacted_bytes = try io.readFileToEnd(alloc, &compacted_pin.?.file, max_bytes);
            const checkpoint = testCheckpoint(id);
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 31);
            var fault = TestFault{ .target = .head_synced };
            if (crash_after_head) {
                store.fault = fault.hook();
                try std.testing.expectError(error.BackgroundHandoffNeedsRecovery, store.detach(id, "new background root", &base, checkpoint, &.{}, .{}));
                try std.testing.expectError(error.SessionPersistenceUncertain, loaded.requireWritable());
            } else {
                _ = try store.detach(id, "new background root", &base, checkpoint, &.{}, .{});
                try std.testing.expect(!loaded.conversation_writer.turn_open);
            }
        }
        // No AdmissionBoundary survives this scope. Resume must use the saved
        // record's selection/closure policy, including after published head.
        for (0..2) |_| {
            var resumed = try fixture.reopen();
            defer resumed.deinit(alloc);
            var store = try Store.init(alloc, &resumed, resumed.active_id);
            defer store.deinit();
            var records = try store.list(alloc);
            defer records.deinit();
            try std.testing.expect(records.turns[0].base_close_tail);
            try std.testing.expectEqual(State.interrupted, records.turns[0].state);
            try std.testing.expect(resumed.state.recovery_checkpoint == null);
            try std.testing.expect(!resumed.conversation_writer.turn_open);
            try std.testing.expectEqual(@as(usize, 0), resumed.conversation_writer.pendingToolCallCount());
            try std.testing.expectEqualStrings("navigation source", resumed.state.history[0].assistant.user.text);
            try std.testing.expectEqual(types.PersistedToolStatus.failure, resumed.state.history[0].assistant.execution.tool_steps[0].tool_results[0].status);
            const restored = try readEvents(alloc, &resumed.log.dir);
            defer alloc.free(restored);
            try std.testing.expectEqualStrings(admission_bytes.?, restored);
            try expectPinnedUnchanged(admission_pin.?.file, admission_bytes.?);
            try expectPinnedUnchanged(compacted_pin.?.file, compacted_bytes.?);
        }
    }
}

test "background turn registered recovery admission restores base before both compaction forms" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_prefix| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            const before = try session.makeAssistantTurn(alloc, "pre-turn request", "pre-turn answer");
            defer session.freeHistoryTurn(alloc, before);
            try loaded.conversation_writer.appendHistoryTurn(alloc, 20, before);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{before});
            defer base.deinit(alloc);
            try store.registerAdmission(id, &base);
            const prefix: ?types.AssistantHistoryTurn = if (with_prefix) .{ .user = .{ .text = @constCast("recovered root") }, .assistant = @constCast("") } else null;
            _ = try loaded.commitContextCompaction(alloc, .{ .summary = @constCast("private compacted execution"), .removed_turn_count = 1, .compaction_count = 1 }, prefix, null, 30);
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = testCheckpoint(id) } }, 31);
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        const before_capture = try readEvents(alloc, &resumed.log.dir);
        defer alloc.free(before_capture);
        var base = try store.captureRecoveryAdmission(resumed.state.history, 1);
        defer base.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), base.history.len);
        try std.testing.expectEqualStrings("pre-turn request", base.history[0].assistant.user.text);
        try std.testing.expectEqualStrings("pre-turn answer", base.history[0].assistant.assistant);
        try std.testing.expectEqual(@as(u64, 1), resumed.state.recovery_checkpoint.?.turn_id);
        const after_capture = try readEvents(alloc, &resumed.log.dir);
        defer alloc.free(after_capture);
        try std.testing.expectEqualStrings(before_capture, after_capture);
        try std.testing.expectError(error.InvalidBackgroundRecovery, store.captureRecoveryAdmission(resumed.state.history, 99));
        _ = try store.detach(1, "recovered root", &base, resumed.state.recovery_checkpoint, &.{}, .{});
        try std.testing.expect(resumed.state.recovery_checkpoint == null);
        try std.testing.expectEqualStrings("pre-turn request", resumed.state.history[0].assistant.user.text);
    }
}

test "background turn admission registration fault is durable" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const id = try store.nextTurnId();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        var fault = TestFault{ .target = .admission_synced };
        store.fault = fault.hook();
        try std.testing.expectError(error.SimulatedCrash, store.registerAdmission(id, &base));
        try std.testing.expect(fault.reached);
        try loaded.requireWritable();
        try std.testing.expect(loaded.state.recovery_checkpoint == null);
        try writeJson(alloc, &store.dir.?, "registry.json", .{ .next_turn_id = @as(u64, 1) });
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    const bytes = try readRequired(alloc, &store.dir.?, "admission.json");
    defer alloc.free(bytes);
    const marker = try std.json.parseFromSlice(RegisteredAdmission, alloc, bytes, .{});
    defer marker.deinit();
    try std.testing.expectEqual(@as(u64, 1), marker.value.turn_id);
    try std.testing.expectEqual(@as(u64, 2), try store.nextTurnId());
}

test "background turn restored attachment and candidate recipients reserve monotonic IDs" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |attached| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            const stream = try store.detach(id, "result", &base, null, &.{}, .{});
            try store.finish(id, .completed, "answer", &.{});
            const recipient = try store.nextTurnId();
            const reminders = try store.pendingReminders(alloc);
            defer types.freePersistedSteering(alloc, reminders);
            var checkpoint = testCheckpoint(recipient);
            checkpoint.execution.steering = reminders;
            var fault = TestFault{ .target = .attachment_prepared };
            if (attached) {
                try store.attachPending(recipient, checkpoint);
                _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = session.ConversationLanguage.literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = .{ .assistant = .{ .user = checkpoint.user, .assistant = @constCast("reported"), .execution = checkpoint.execution } } } }, 40);
            } else {
                stream.fault = fault.hook();
                try std.testing.expectError(error.SimulatedCrash, store.attachPending(recipient, checkpoint));
            }
            // A registry counter can lag recipient allocation after a crash. The
            // typed persisted identities, not that counter alone, bound reuse.
            try writeJson(alloc, &store.dir.?, "registry.json", .{ .next_turn_id = @as(u64, 1) });
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        try std.testing.expectEqual(@as(u64, 3), try store.nextTurnId());
    }
}

test "background turn terminal no-save details release ancestry without dropping own execution" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |compacted| {
        var store = try Store.init(alloc, null, "ephemeral");
        defer store.deinit();
        const first = try session.makeAssistantTurn(alloc, "unrelated ancestor one", "old answer one");
        defer session.freeHistoryTurn(alloc, first);
        const second = try session.makeAssistantTurn(alloc, "unrelated ancestor two", "old answer two");
        defer session.freeHistoryTurn(alloc, second);
        var base = try store.captureAdmission(&.{ first, second });
        defer base.deinit(alloc);
        const id = try store.nextTurnId();
        const stream = try store.detach(id, "own root request", &base, null, &.{}, .{ .turns = base.history, .inherited = .{ .count = base.history.len } });
        var calls = [_]types.ToolCall{.{ .id = "own-call", .name = "read_file", .arguments_json = "{}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("own-call"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("own tool output"), .output_bytes = 15, .stored_output_bytes = 15 }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        if (compacted) try stream.commitContextCompaction(.{ .summary = @constCast("own compaction summary"), .removed_turn_count = 1, .compaction_count = 1 }, .{ .user = .{ .text = @constCast("own root request") }, .assistant = @constCast(""), .execution = .{ .tool_steps = &steps } }, .{ .turns = 1 });
        var reminders = [_]types.PersistedSteering{.{ .text = @constCast("<system-reminder>\nowned result\n</system-reminder>"), .after_tool_step_count = if (compacted) 0 else 1, .host_reminder = .{ .kind = .background_turn_result, .id = "background:ephemeral:prior:1" } }};
        const execution: types.ExecutionMemory = .{ .tool_steps = if (compacted) &.{} else &steps, .steering = &reminders };
        const terminal: types.FinishedPrompt = .{ .turn = .{ .assistant = .{ .user = .{ .text = @constCast("own root request") }, .assistant = @constCast("own final reply"), .execution = execution } } };
        try stream.appendFinishedPrompt(terminal);
        try store.finish(id, .completed, "own final reply", &.{"own-file.zig"});
        try std.testing.expectEqual(@as(usize, 0), stream.memory_inherited.count);
        var detail = try store.loadDetail(id, alloc);
        defer detail.deinit();
        try std.testing.expectEqual(@as(usize, if (compacted) 3 else 1), detail.history.len);
        for (detail.history) |turn| switch (turn) {
            .assistant => |entry| try std.testing.expectEqualStrings("own root request", entry.user.text),
            .compacted_summary => |entry| try std.testing.expectEqualStrings("own compaction summary", entry.summary),
            .interrupted => return error.TestUnexpectedResult,
        };
        const tool_turn = detail.history[if (compacted) 1 else 0].assistant;
        try std.testing.expectEqualStrings("own-call", tool_turn.execution.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings("own tool output", tool_turn.execution.tool_steps[0].tool_results[0].output);
        const final = detail.history[detail.history.len - 1].assistant;
        try std.testing.expectEqualStrings("own final reply", final.assistant);
        try std.testing.expectEqual(types.HostReminderKind.background_turn_result, final.execution.steering[0].host_reminder.?.kind);
        try std.testing.expectEqualStrings("background:ephemeral:prior:1", final.execution.steering[0].host_reminder.?.id);
        try std.testing.expectError(error.InvalidBackgroundTurnState, stream.appendFinishedPrompt(terminal));
    }
}

test "background turn late handoff copies completed canonical batch while end hooks remain active" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        const prior = try session.makeAssistantTurn(alloc, "previous request", "previous answer");
        defer session.freeHistoryTurn(alloc, prior);
        try loaded.conversation_writer.appendHistoryTurn(alloc, 20, prior);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const id = try store.nextTurnId();
        var base = try store.captureAdmission(&.{prior});
        defer base.deinit(alloc);
        try store.registerAdmission(id, &base);
        var calls = [_]types.ToolCall{.{ .id = "completed-call", .name = "read_file", .arguments_json = "{}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("completed-call"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("completed output"), .output_handle = @constCast("result-read_file.txt"), .output_bytes = 16, .stored_output_bytes = 16 }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var steering = [_]types.PersistedSteering{.{ .text = @constCast("steering retained at completion"), .assistant_prefix = @constCast("before steering"), .after_tool_step_count = 1 }};
        var checkpoint = testCheckpoint(id);
        checkpoint.execution = .{ .tool_steps = &steps, .steering = &steering };
        _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 30);
        const finished: types.HistoryTurn = .{ .assistant = .{ .user = checkpoint.user, .assistant = @constCast("completed final reply"), .execution = checkpoint.execution } };
        _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = session.ConversationLanguage.literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = finished } }, 40);
        try std.testing.expect(loaded.state.recovery_checkpoint == null);
        try std.testing.expect(!loaded.conversation_writer.turn_open);
        const completed_seq = loaded.conversation_writer.last_seq;
        try std.testing.expect(completed_seq > base.seq);
        var pinned = try tree_mod.pin_events(&loaded.log.dir, .read_only);
        defer pinned.file.close(io.getIo());
        const committed_bytes = try io.readFileToEnd(alloc, &pinned.file, max_bytes);
        defer alloc.free(committed_bytes);
        // The process has not returned: end hooks still own this root. There
        // is no checkpoint to copy, but its committed event batch is required.
        const stream = try store.detach(id, "original background request", &base, null, &.{"before-hook.zig"}, .{});
        try std.testing.expectEqual(completed_seq, stream.writer.?.last_seq);
        try std.testing.expect(stream.recovery == null);
        const background_bytes = try readEvents(alloc, &stream.dir.?);
        defer alloc.free(background_bytes);
        try std.testing.expectEqualStrings(committed_bytes, background_bytes);
        const foreground_bytes = try readEvents(alloc, &loaded.log.dir);
        defer alloc.free(foreground_bytes);
        try std.testing.expectEqualStrings(base.events, foreground_bytes);
        try expectPinnedUnchanged(pinned.file, committed_bytes);
        // Hook work after handoff is still attributed to the same root.
        try stream.updateChangedFiles(&.{ "before-hook.zig", "after-hook.zig" });
        try store.finish(id, .completed, "completed final reply", &.{ "before-hook.zig", "after-hook.zig" });
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 1), resumed.state.history.len);
    try std.testing.expectEqualStrings("previous request", resumed.state.history[0].assistant.user.text);
    var detail = try store.loadDetail(1, alloc);
    defer detail.deinit();
    try std.testing.expectEqual(State.completed, detail.snapshot.turns[0].state);
    try std.testing.expectEqualStrings("after-hook.zig", detail.snapshot.turns[0].changed_files[1]);
    try std.testing.expectEqual(@as(usize, 2), detail.history.len);
    const completed = detail.history[1].assistant;
    try std.testing.expectEqualStrings("completed final reply", completed.assistant);
    try std.testing.expectEqualStrings("completed-call", completed.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("completed output", completed.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings("steering retained at completion", completed.execution.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), completed.execution.steering[0].after_tool_step_count);
    try std.testing.expect(detail.checkpoint == null);
    const reminders = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, reminders);
    try std.testing.expectEqual(@as(usize, 1), reminders.len);
}

test "background turn no-save late handoff retains every completed batch after earlier compaction" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |compacted| {
        var store = try Store.init(alloc, null, "memory-late");
        defer store.deinit();
        const ancestor_one = try session.makeAssistantTurn(alloc, "ancestor one", "old one");
        defer session.freeHistoryTurn(alloc, ancestor_one);
        const ancestor_two = try session.makeAssistantTurn(alloc, "ancestor two", "old two");
        defer session.freeHistoryTurn(alloc, ancestor_two);
        var base = try store.captureAdmission(&.{ ancestor_one, ancestor_two });
        defer base.deinit(alloc);
        const id = try store.nextTurnId();
        var calls = [_]types.ToolCall{.{ .id = "late-memory-call", .name = "read_file", .arguments_json = "{}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("late-memory-call"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("done"), .output_bytes = 4, .stored_output_bytes = 4 }};
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var steering = [_]types.PersistedSteering{.{ .text = @constCast("<system-reminder>\nretained report\n</system-reminder>"), .after_tool_step_count = 0, .host_reminder = .{ .kind = .background_turn_result, .id = "background:memory-late:prior:1" } }};
        const first_batch: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("own request") }, .assistant = @constCast("first completed batch"), .execution = .{ .tool_steps = &steps } } };
        // Same user text as an ancestor is not ancestry: the explicit range,
        // rather than text comparison, must preserve this new root's batch.
        const second_batch: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("ancestor two") }, .assistant = @constCast("new continuation final"), .execution = .{ .steering = &steering } } };
        const source = [_]types.HistoryTurn{ ancestor_one, ancestor_two, first_batch, second_batch };
        const inherited: HistoryRange = .{ .count = 2 };
        const cut: types.ContextHistoryCut = .{ .turns = 1 };
        const current = if (compacted)
            try session.prepareCompactedHistory(alloc, &source, .{ .summary = @constCast("own earlier compaction"), .removed_turn_count = 1, .compaction_count = 1 }, cut)
        else
            try session.dupeHistoryTurnSlice(alloc, &source);
        defer session.freeHistoryTurnSlice(alloc, current);
        const current_inherited = if (compacted) inherited.afterCompaction(&source, cut) else inherited;
        const stream = try store.detach(id, "own request", &base, null, &.{"before-hook.zig"}, .{ .turns = current, .inherited = current_inherited });
        try std.testing.expect(stream.recovery == null);
        try stream.updateChangedFiles(&.{ "before-hook.zig", "after-hook.zig" });
        try store.finish(id, .completed, "new continuation final", &.{ "before-hook.zig", "after-hook.zig" });
        var detail = try store.loadDetail(id, alloc);
        defer detail.deinit();
        const own_start: usize = if (compacted) 1 else 0;
        try std.testing.expectEqual(own_start + 2, detail.history.len);
        const first_saved = detail.history[own_start].assistant;
        const second_saved = detail.history[own_start + 1].assistant;
        try std.testing.expectEqualStrings("first completed batch", first_saved.assistant);
        try std.testing.expectEqualStrings("late-memory-call", first_saved.execution.tool_steps[0].tool_calls[0].id);
        try std.testing.expectEqualStrings("done", first_saved.execution.tool_steps[0].tool_results[0].output);
        try std.testing.expectEqualStrings("new continuation final", second_saved.assistant);
        try std.testing.expectEqualStrings("background:memory-late:prior:1", second_saved.execution.steering[0].host_reminder.?.id);
        try std.testing.expectEqualStrings("after-hook.zig", detail.snapshot.turns[0].changed_files[1]);
    }
}

test "background turn canonical rebinding preserves the existing lock streams and IDs" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var initial = try fixture.start();
    var initial_owned = true;
    defer if (initial_owned) initial.deinit(alloc);
    var relocated: log.LoadedWritableSession = undefined;
    var relocated_owned = false;
    defer if (relocated_owned) relocated.deinit(alloc);
    var store = try Store.init(alloc, &initial, initial.active_id);
    defer store.deinit();
    const id = try store.nextTurnId();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    const stream = try store.detach(id, "rebinding root", &base, testCheckpoint(id), &.{}, .{});
    const lock_handle = initial.log.writer_lock.?.file.handle;
    relocated = initial;
    relocated_owned = true;
    initial_owned = false;
    initial = undefined;
    store.rebindCanonical(&relocated);
    try std.testing.expect(store.canonical.? == &relocated);
    try std.testing.expect(stream.artifacts.? == &relocated.log.dir);
    try std.testing.expectEqual(lock_handle, relocated.log.writer_lock.?.file.handle);
    const turn = try session.makeAssistantTurn(alloc, "rebinding root", "finished after move");
    defer session.freeHistoryTurn(alloc, turn);
    try stream.appendFinishedPrompt(.{ .turn = turn });
    try store.finish(id, .completed, "finished after move", &.{});
    try std.testing.expectEqual(@as(u64, 2), try store.nextTurnId());
    var detail = try store.loadDetail(id, alloc);
    defer detail.deinit();
    try std.testing.expectEqualStrings("finished after move", detail.history[0].assistant.assistant);
}

test "background turn record snapshots serialize live tracked file updates" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, null, "snapshot-race");
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    const id = try store.nextTurnId();
    const stream = try store.detach(id, "live root", &base, null, &.{}, .{});
    const Update = struct {
        stream: *Stream,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            for (0..200) |index| {
                const paths: []const []const u8 = if (index % 2 == 0) &.{"first.zig"} else &.{ "second.zig", "third.zig" };
                self.stream.updateChangedFiles(paths) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    var update = Update{ .stream = stream };
    {
        const thread = try std.Thread.spawn(.{}, Update.run, .{&update});
        defer thread.join();
        for (0..200) |_| {
            var snapshot = try store.list(alloc);
            defer snapshot.deinit();
            const paths = snapshot.turns[0].changed_files;
            switch (paths.len) {
                0 => {},
                1 => try std.testing.expectEqualStrings("first.zig", paths[0]),
                2 => {
                    try std.testing.expectEqualStrings("second.zig", paths[0]);
                    try std.testing.expectEqualStrings("third.zig", paths[1]);
                },
                else => return error.TestUnexpectedResult,
            }
            const pending = try store.pendingReminders(alloc);
            defer types.freePersistedSteering(alloc, pending);
            try std.testing.expectEqual(@as(usize, 0), pending.len);
        }
    }
    try std.testing.expect(update.failure == null);
    try store.finish(id, .completed, "final", &.{ "second.zig", "third.zig" });
}

test "background turn initial receipt prevents duplicate selection when report backgrounds before worker checkpoint" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |saved| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, if (saved) &loaded else null, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        const result_id = try store.nextTurnId();
        _ = try store.detach(result_id, "background work", &base, null, &.{}, .{});
        try store.finish(result_id, .completed, "background answer", &.{"tracked.zig"});
        const report_id = try store.nextTurnId();
        const frozen = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, frozen);
        const stale_frozen = try types.dupePersistedSteering(alloc, frozen);
        defer types.freePersistedSteering(alloc, stale_frozen);
        var report_base = try store.captureAdmission(&.{});
        defer report_base.deinit(alloc);
        var initial = testCheckpoint(report_id);
        initial.user.host_continuation = true;
        initial.assistant_source = @constCast("");
        initial.consumed_provider_attempts = 0;
        var skills = [_]codec.RecoverySkillBinding{.{ .name = @constCast("review"), .path = @constCast("/skills/selected/review") }};
        initial.skill_bindings = &skills;
        initial.execution.steering = frozen;
        // Runtime performs this while admission remains serialized and the
        // worker is suspended. No first provider/worker checkpoint is needed.
        try store.attachPending(report_id, initial);
        _ = try store.detach(report_id, "report background result", &report_base, initial, &.{}, .{});
        const next_id = try store.nextTurnId();
        const next_pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, next_pending);
        try std.testing.expectEqual(@as(usize, 0), next_pending.len);
        var stale_next = testCheckpoint(next_id);
        stale_next.execution.steering = stale_frozen;
        // Defensive rejection also covers a preflight that incorrectly kept
        // an older frozen array. selected==0 must not authorize those bytes.
        try std.testing.expectError(error.BackgroundReminderRecipientMismatch, store.attachPending(next_id, stale_next));
        try std.testing.expect(!store.needsRecovery());
        if (saved) try std.testing.expect(loaded.state.recovery_checkpoint == null);
        var report = try store.loadDetail(report_id, alloc);
        defer report.deinit();
        try std.testing.expectEqual(report_id, report.checkpoint.?.turn_id);
        try std.testing.expectEqual(@as(usize, 0), report.checkpoint.?.consumed_provider_attempts);
        try std.testing.expectEqualStrings("review", report.checkpoint.?.skill_bindings[0].name);
        try std.testing.expectEqualStrings("/skills/selected/review", report.checkpoint.?.skill_bindings[0].path);
        try std.testing.expectEqualStrings(frozen[0].host_reminder.?.id, report.checkpoint.?.execution.steering[0].host_reminder.?.id);
        // Replaying the same recipient's exact checkpoint is allowed; it is
        // not a second attachment or a new recipient.
        try store.attachPending(report_id, initial);
        var records = try store.list(alloc);
        defer records.deinit();
        try std.testing.expectEqual(report_id, records.turns[0].attachment.?.recipient_turn_id);
    }
}

test "background turn failed initial recipient is pending or attached according to durable receipt" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]Boundary{ .attachment_prepared, .recipient_synced }) |point| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        var frozen: []types.PersistedSteering = &.{};
        defer types.freePersistedSteering(alloc, frozen);
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const result_id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            const stream = try store.detach(result_id, "background work", &base, null, &.{}, .{});
            try store.finish(result_id, .completed, "background answer", &.{});
            const report_id = try store.nextTurnId();
            frozen = try store.pendingReminders(alloc);
            var initial = testCheckpoint(report_id);
            initial.user.host_continuation = true;
            initial.assistant_source = @constCast("");
            initial.consumed_provider_attempts = 0;
            initial.execution.steering = frozen;
            var fault = TestFault{ .target = point };
            store.fault = fault.hook();
            stream.fault = fault.hook();
            try std.testing.expectError(error.SimulatedCrash, store.attachPending(report_id, initial));
            try std.testing.expect(store.needsRecovery());
            try std.testing.expectError(error.SessionPersistenceUncertain, store.nextTurnId());
        }
        {
            var resumed = try fixture.reopen();
            defer resumed.deinit(alloc);
            var store = try Store.init(alloc, &resumed, resumed.active_id);
            defer store.deinit();
            const pending = try store.pendingReminders(alloc);
            defer types.freePersistedSteering(alloc, pending);
            const received = point == .recipient_synced;
            try std.testing.expectEqual(@as(usize, if (received) 0 else 1), pending.len);
            const next_id = try store.nextTurnId();
            try std.testing.expectEqual(@as(u64, 3), next_id);
            if (!received) {
                // Failed before receipt: no report was consumed. A new real
                // admission may attach it after resume, with no phantom claim.
                var initial = testCheckpoint(next_id);
                initial.user.host_continuation = true;
                initial.assistant_source = @constCast("");
                initial.consumed_provider_attempts = 0;
                initial.execution.steering = pending;
                try store.attachPending(next_id, initial);
            } else {
                try std.testing.expectEqual(@as(u64, 2), resumed.state.recovery_checkpoint.?.turn_id);
                try std.testing.expectEqual(@as(usize, 0), resumed.state.recovery_checkpoint.?.consumed_provider_attempts);
            }
            const wrong_recipient: u64 = if (received) next_id else 2;
            var stale = testCheckpoint(wrong_recipient);
            stale.execution.steering = frozen;
            try std.testing.expectError(error.BackgroundReminderRecipientMismatch, store.attachPending(wrong_recipient, stale));
        }
        var repeated = try fixture.reopen();
        defer repeated.deinit(alloc);
        var repeated_store = try Store.init(alloc, &repeated, repeated.active_id);
        defer repeated_store.deinit();
        const pending_again = try repeated_store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending_again);
        try std.testing.expectEqual(@as(usize, 0), pending_again.len);
    }
}

test "background turn already attached checkpoint still validates exact reminder content" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, null, "content-check");
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    const result_id = try store.nextTurnId();
    _ = try store.detach(result_id, "work", &base, null, &.{}, .{});
    try store.finish(result_id, .completed, "answer", &.{});
    const recipient = try store.nextTurnId();
    const pending = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, pending);
    var checkpoint = testCheckpoint(recipient);
    checkpoint.execution.steering = pending;
    try store.attachPending(recipient, checkpoint);
    const corrupted = try types.dupePersistedSteering(alloc, pending);
    defer types.freePersistedSteering(alloc, corrupted);
    corrupted[0].text[0] = 'X';
    checkpoint.execution.steering = corrupted;
    try std.testing.expectError(error.BackgroundReminderMismatch, store.attachPending(recipient, checkpoint));
    try std.testing.expect(!store.needsRecovery());
}

test "background turn exact tracked admission paths survive compaction resume and publication faults" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const exact_path = "/workspace" ++ ("/nested" ** 40) ++ "/tracked-file.zig";
    for ([_]bool{ false, true }) |fail_after_paths| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            const id = try store.nextTurnId();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            try store.registerAdmission(id, &base);
            _ = try loaded.commitContextCompaction(alloc, .{ .summary = @constCast("current root checkpoint"), .removed_turn_count = 0, .compaction_count = 1 }, null, null, 20);
            var checkpoint = testCheckpoint(id);
            var skills = [_]codec.RecoverySkillBinding{.{ .name = @constCast("review"), .path = @constCast("/skills/exact-review") }};
            checkpoint.skill_bindings = &skills;
            _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 21);
            var fault = TestFault{ .target = .admission_changes_synced };
            if (fail_after_paths) {
                store.fault = fault.hook();
                try std.testing.expectError(error.SimulatedCrash, store.updateAdmissionChangedFiles(id, &.{ exact_path, "/workspace/second.zig" }));
                try std.testing.expect(fault.reached);
            } else {
                try store.updateAdmissionChangedFiles(id, &.{ exact_path, "/workspace/second.zig" });
                // Same-turn registration may happen again without erasing the
                // already observed raw paths or rebasing them from display text.
                try store.registerAdmission(id, &base);
                try std.testing.expectError(error.BackgroundAdmissionNotRegistered, store.updateAdmissionChangedFiles(id + 1, &.{"wrong-root.zig"}));
                store.fault = fault.hook();
                try store.updateAdmissionChangedFiles(id, &.{ exact_path, "/workspace/second.zig" });
                try std.testing.expect(!fault.reached);
            }
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        const paths = try store.admissionChangedFiles(1, alloc);
        defer {
            for (paths) |path| alloc.free(path);
            if (paths.len != 0) alloc.free(paths);
        }
        try std.testing.expectEqual(@as(usize, 2), paths.len);
        try std.testing.expectEqualStrings(exact_path, paths[0]);
        try std.testing.expectEqualStrings("/workspace/second.zig", paths[1]);
        const unrelated = try store.admissionChangedFiles(99, alloc);
        defer if (unrelated.len != 0) alloc.free(unrelated);
        try std.testing.expectEqual(@as(usize, 0), unrelated.len);
        var base = try store.captureRecoveryAdmission(resumed.state.history, 1);
        defer base.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), base.history.len);
        const stream = try store.detach(1, "original background request", &base, resumed.state.recovery_checkpoint, paths, .{});
        var active = try store.loadDetail(1, alloc);
        defer active.deinit();
        try std.testing.expectEqualStrings(exact_path, active.snapshot.turns[0].changed_files[0]);
        try std.testing.expectEqualStrings("/skills/exact-review", active.checkpoint.?.skill_bindings[0].path);
        const turn = try session.makeAssistantTurn(alloc, "original background request", "completed after resume");
        defer session.freeHistoryTurn(alloc, turn);
        try stream.appendFinishedPrompt(.{ .turn = turn });
        try store.finish(1, .completed, "completed after resume", paths);
        const pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        const body = types.hostReminderBody(pending[0].text);
        const result = try std.json.parseFromSlice(std.json.Value, alloc, body[result_scope_note.len..], .{});
        defer result.deinit();
        try std.testing.expectEqualStrings(exact_path, result.value.object.get("changed_files").?.array.items[0].string);
    }
}

test "background turn terminal retirement closes execution handles and preserves detail and attachment" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const id = try store.nextTurnId();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        const stream = try store.detach(id, "retired request", &base, testCheckpoint(id), &.{}, .{});
        store.retireStream(id);
        try std.testing.expect(stream.writer != null and stream.dir != null);
        try store.finish(id, .interrupted, "saved interrupted reply", &.{"owned.zig"});
        const lock_handle = loaded.log.writer_lock.?.file.handle;
        store.retireStream(id);
        store.retireStream(id);
        try std.testing.expect(stream.retired);
        try std.testing.expect(stream.writer == null and stream.dir == null and stream.recovery == null);
        try std.testing.expectEqual(lock_handle, loaded.log.writer_lock.?.file.handle);
        try std.testing.expectError(error.BackgroundStreamRetired, stream.setRecoveryCheckpoint(testCheckpoint(id)));
        try std.testing.expectError(error.BackgroundStreamRetired, stream.clearRecoveryCheckpoint());
        var ledger = usage.Usage.initFresh();
        defer ledger.deinit(alloc);
        var usage_snapshot = try ledger.snapshot(alloc);
        defer usage_snapshot.deinit(alloc);
        try std.testing.expectError(error.BackgroundStreamRetired, stream.persistUsageCheckpoint(usage_snapshot));
        for (0..3) |_| {
            var detail = try store.loadDetail(id, alloc);
            defer detail.deinit();
            try std.testing.expectEqualStrings("saved interrupted reply", detail.snapshot.turns[0].final_reply);
            try std.testing.expectEqualStrings("private partial answer", detail.checkpoint.?.assistant_source);
            try std.testing.expect(stream.writer == null and stream.dir == null and stream.recovery == null);
        }
        const pending = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, pending);
        var recipient = testCheckpoint(try store.nextTurnId());
        recipient.execution.steering = pending;
        try store.attachPending(recipient.turn_id, recipient);
        try std.testing.expect(stream.writer == null and stream.dir == null);
        var records = try store.list(alloc);
        defer records.deinit();
        try std.testing.expectEqual(recipient.turn_id, records.turns[0].attachment.?.recipient_turn_id);
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    for (store.streams.items) |stream| try std.testing.expect(stream.retired and stream.writer == null and stream.dir == null and stream.recovery == null);
    var detail = try store.loadDetail(1, alloc);
    defer detail.deinit();
    try std.testing.expectEqualStrings("private partial answer", detail.checkpoint.?.assistant_source);
    const pending = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, pending);
    try std.testing.expectEqual(@as(usize, 0), pending.len);
}

test "background turn resumed terminal streams do not retain one directory or event descriptor per result" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        for (0..8) |_| {
            const id = try store.nextTurnId();
            const stream = try store.detach(id, "completed root", &base, null, &.{}, .{});
            const turn = try session.makeAssistantTurn(alloc, "completed root", "completed reply");
            defer session.freeHistoryTurn(alloc, turn);
            try stream.appendFinishedPrompt(.{ .turn = turn });
            try store.finish(id, .completed, "completed reply", &.{});
            store.retireStream(id);
            try std.testing.expect(stream.writer == null and stream.dir == null);
        }
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 8), store.streams.items.len);
    for (store.streams.items) |stream| {
        try std.testing.expect(stream.writer == null and stream.dir == null);
        var detail = try store.loadDetail(stream.record.turn_id, alloc);
        defer detail.deinit();
        try std.testing.expectEqualStrings("completed reply", detail.history[0].assistant.assistant);
        try std.testing.expect(stream.writer == null and stream.dir == null);
    }
}

test "background turn path ledger reuses cumulative strings and replaces prior owned versions" {
    const alloc = std.testing.allocator;
    var store = try Store.init(alloc, null, "ledger-ownership");
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    const id = try store.nextTurnId();
    const stream = try store.detach(id, "root", &base, null, &.{}, .{});
    try stream.updateChangedFiles(&.{"first.zig"});
    const first_string = stream.record.changed_files[0].ptr;
    var prior = try store.list(alloc);
    defer prior.deinit();
    try stream.updateChangedFiles(&.{ "first.zig", "second.zig" });
    try std.testing.expect(stream.record.changed_files[0].ptr == first_string);
    const list_pointer = stream.record.changed_files.ptr;
    try stream.updateChangedFiles(&.{ "first.zig", "second.zig" });
    try std.testing.expect(stream.record.changed_files.ptr == list_pointer);
    try std.testing.expectEqualStrings("first.zig", prior.turns[0].changed_files[0]);
    try stream.updateChangedFiles(&.{"replacement.zig"});
    try std.testing.expectEqualStrings("replacement.zig", stream.record.changed_files[0]);
    try stream.updateChangedFiles(&.{});
    try std.testing.expectEqual(@as(usize, 0), stream.record.changed_files.len);
    try stream.updateChangedFiles(&.{"final.zig"});
    const final_pointer = stream.record.changed_files.ptr;
    try store.finish(id, .completed, "reply", &.{"final.zig"});
    try std.testing.expect(stream.record.changed_files.ptr == final_pointer);
    store.retireStream(id);
    var detail = try store.loadDetail(id, alloc);
    defer detail.deinit();
    try std.testing.expectEqualStrings("final.zig", detail.snapshot.turns[0].changed_files[0]);
}

test "background turn path ledger ownership follows a postpublication fault" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var loaded = try fixture.start();
    defer loaded.deinit(alloc);
    var store = try Store.init(alloc, &loaded, loaded.active_id);
    defer store.deinit();
    var base = try store.captureAdmission(&.{});
    defer base.deinit(alloc);
    const id = try store.nextTurnId();
    const stream = try store.detach(id, "root", &base, null, &.{}, .{});
    try stream.updateChangedFiles(&.{"first.zig"});
    const first = stream.record.changed_files[0].ptr;
    var fault = TestFault{ .target = .changes_synced };
    stream.fault = fault.hook();
    try std.testing.expectError(error.SimulatedCrash, stream.updateChangedFiles(&.{ "first.zig", "second.zig" }));
    try std.testing.expect(stream.record.changed_files[0].ptr == first);
    try std.testing.expectEqualStrings("second.zig", stream.record.changed_files[1]);
    var snapshot = try store.list(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("second.zig", snapshot.turns[0].changed_files[1]);
}

test "background turn path ledger prefix transfer is allocation failure atomic" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            var store = try Store.init(alloc, null, "ledger-failure");
            defer store.deinit();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            const id = try store.nextTurnId();
            const stream = try store.detach(id, "root", &base, null, &.{}, .{});
            try stream.updateChangedFiles(&.{"first.zig"});
            try stream.updateChangedFiles(&.{ "first.zig", "second.zig" });
            try stream.updateChangedFiles(&.{"replacement.zig"});
            try store.finish(id, .completed, "reply", &.{"replacement.zig"});
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

fn finishedResultFixture(store: *Store, base: *const AdmissionBoundary) !TurnId {
    const id = try store.nextTurnId();
    _ = try store.detach(id, "lossless work", base, null, &.{}, .{});
    try store.finish(id, .completed, "lossless answer", &.{});
    return id;
}

fn expectPending(store: *Store, expected: usize) !void {
    const pending = try store.pendingReminders(std.testing.allocator);
    defer types.freePersistedSteering(std.testing.allocator, pending);
    try std.testing.expectEqual(expected, pending.len);
}

test "background turn result survives process death right after the recipient checkpoint clear" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        _ = try finishedResultFixture(&store, &base);
        const frozen = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, frozen);
        var checkpoint = testCheckpoint(try store.nextTurnId());
        checkpoint.execution.steering = frozen;
        try store.attachPending(checkpoint.turn_id, checkpoint);
        try expectPending(&store, 0);
        // The cancelled recipient clears its checkpoint; the process dies
        // before its interrupted turn reaches history.
        _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_cleared = .{} }, 30);
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    try expectPending(&store, 1);
    try std.testing.expect(store.streams.items[0].record.attachment == null);
    // The released result now attaches exactly once to a new recipient.
    const frozen = try store.pendingReminders(alloc);
    defer types.freePersistedSteering(alloc, frozen);
    var next = testCheckpoint(try store.nextTurnId());
    next.execution.steering = frozen;
    try store.attachPending(next.turn_id, next);
    try expectPending(&store, 0);
}

test "background turn cancelled recipient returns its unread result to pending once" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |saved| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, if (saved) &loaded else null, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        _ = try finishedResultFixture(&store, &base);
        const frozen = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, frozen);
        const recipient = try store.nextTurnId();
        var checkpoint = testCheckpoint(recipient);
        checkpoint.execution.steering = frozen;
        try store.attachPending(recipient, checkpoint);
        try std.testing.expect(store.hasUndeliveredAttachment(recipient));
        // Cancelled before its first provider request read the reminder.
        if (saved) _ = try loaded.appendEvent(alloc, .{ .recovery_checkpoint_cleared = .{} }, 30);
        try store.releaseUndelivered(recipient, null);
        try store.releaseUndelivered(recipient, null);
        try std.testing.expect(!store.hasUndeliveredAttachment(recipient));
        try expectPending(&store, 1);
        if (saved) {
            var resumed_view = try store.list(alloc);
            defer resumed_view.deinit();
            try std.testing.expect(resumed_view.turns[0].attachment == null);
        }
        // A still-resumable recovery checkpoint keeps its reservation.
        const again = try store.pendingReminders(alloc);
        defer types.freePersistedSteering(alloc, again);
        var kept = testCheckpoint(try store.nextTurnId());
        kept.execution.steering = again;
        try store.attachPending(kept.turn_id, kept);
        try store.releaseUndelivered(kept.turn_id, kept);
        try expectPending(&store, 0);
        try std.testing.expect(store.hasUndeliveredAttachment(kept.turn_id));
    }
}

test "background turn committed recipient delivers once across resume" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |crash_before_confirm| {
        var fixture = try TestRoot.init();
        defer fixture.deinit();
        {
            var loaded = try fixture.start();
            defer loaded.deinit(alloc);
            var store = try Store.init(alloc, &loaded, loaded.active_id);
            defer store.deinit();
            var base = try store.captureAdmission(&.{});
            defer base.deinit(alloc);
            _ = try finishedResultFixture(&store, &base);
            const frozen = try store.pendingReminders(alloc);
            defer types.freePersistedSteering(alloc, frozen);
            const recipient = try store.nextTurnId();
            var checkpoint = testCheckpoint(recipient);
            checkpoint.execution.steering = frozen;
            try store.attachPending(recipient, checkpoint);
            const turn: types.HistoryTurn = .{ .interrupted = .{ .user = checkpoint.user, .assistant = @constCast("partial report"), .execution = checkpoint.execution } };
            _ = try loaded.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = session.ConversationLanguage.literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 40);
            if (!crash_before_confirm) {
                try store.confirmDelivery(recipient, turn);
                try std.testing.expect(store.streams.items[0].record.attachment.?.delivered);
                // Retirement after a committed delivery never reopens it.
                try store.releaseUndelivered(recipient, null);
            }
            try expectPending(&store, 0);
        }
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        try expectPending(&store, 0);
        try std.testing.expect(store.streams.items[0].record.attachment.?.delivered);
        try std.testing.expectEqual(@as(u64, 2), store.streams.items[0].record.attachment.?.recipient_turn_id);
    }
}

test "background detail capability reads owning session results while live retired and resumed" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const results = @import("result_store.zig");
    const Check = struct {
        fn read(store: *const Store, handle: []const u8) !void {
            var capability = (try store.openDetailCapability(std.testing.allocator)).?;
            defer capability.deinit();
            var reader = try @import("result_store.zig").openReaderManaged(std.testing.allocator, &capability, handle);
            defer reader.deinit();
            const bytes = try reader.readPage(std.testing.allocator, 0, 1024);
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings("OWNING_SESSION_RESULT\nfull final line\n", bytes);
            try std.testing.expectError(error.SessionChildReadOnly, capability.createExclusiveFile(std.testing.allocator, .tool_results, "detail-must-not-write.txt"));
        }
    };
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var handle: ?[]u8 = null;
    defer if (handle) |value| alloc.free(value);
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        const path = try io.dirRealpathAlloc(alloc, loaded.log.dir.dir, ".");
        defer alloc.free(path);
        var writable = try session_child_store.SessionChildCapability.init(alloc, loaded.log.dir.dir, path, .writable);
        defer writable.deinit();
        handle = try results.storeLargeResultManaged(alloc, &writable, "private-read", "read_file", "OWNING_SESSION_RESULT\nfull final line\n");
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        const turn_id = try store.nextTurnId();
        _ = try store.detach(turn_id, "read private file", &base, null, &.{}, .{});
        try Check.read(&store, handle.?);
        try store.finish(turn_id, .completed, "read complete", &.{});
        store.retireStream(turn_id);
        try Check.read(&store, handle.?);
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    try Check.read(&store, handle.?);
    var ephemeral = try Store.init(alloc, null, "memory");
    defer ephemeral.deinit();
    try std.testing.expect((try ephemeral.openDetailCapability(alloc)) == null);
}

test "background request continuation identity survives detach and resume" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const wrapped = types.host_reminder_open ++ "Continue the background report" ++ types.host_reminder_close;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        for ([_]bool{ true, false }) |host_continuation| {
            const turn_id = try store.nextTurnId();
            var checkpoint = testCheckpoint(turn_id);
            checkpoint.user.text = @constCast(wrapped);
            checkpoint.user.host_continuation = host_continuation;
            _ = try store.detach(turn_id, wrapped, &base, checkpoint, &.{}, .{});
            try store.finish(turn_id, .completed, "report complete", &.{});
            store.retireStream(turn_id);
        }
        var listed = try store.list(alloc);
        defer listed.deinit();
        try std.testing.expect(listed.turns[0].host_continuation);
        try std.testing.expect(!listed.turns[1].host_continuation);
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    var listed = try store.list(alloc);
    defer listed.deinit();
    try std.testing.expect(listed.turns[0].host_continuation);
    try std.testing.expect(!listed.turns[1].host_continuation);

    // A completed root can detach after its checkpoint was cleared. Only
    // root-owned typed history, never inherited context or matching bytes,
    // determines that request's provenance.
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast(wrapped) }, .assistant = @constCast("prior context") } },
        .{ .assistant = .{ .user = .{ .text = @constCast(wrapped), .host_continuation = true }, .assistant = @constCast("report complete") } },
    };
    var ephemeral = try Store.init(alloc, null, "memory");
    defer ephemeral.deinit();
    var base = try ephemeral.captureAdmission(history[0..1]);
    defer base.deinit(alloc);
    _ = try ephemeral.detach(try ephemeral.nextTurnId(), wrapped, &base, null, &.{}, .{ .turns = &history, .inherited = .{ .count = 1 } });
    var memory = try ephemeral.list(alloc);
    defer memory.deinit();
    try std.testing.expect(memory.turns[0].host_continuation);
}

test "background record keeps workspace references in a sidecar older readers ignore" {
    const sync_guard = io.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var fixture = try TestRoot.init();
    defer fixture.deinit();
    var turn_id: TurnId = 0;
    {
        var loaded = try fixture.start();
        defer loaded.deinit(alloc);
        var store = try Store.init(alloc, &loaded, loaded.active_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        turn_id = try store.nextTurnId();
        const stream = try store.detach(turn_id, "request", &base, testCheckpoint(turn_id), &.{}, .{});
        try stream.associateWorkspaceCheckpoints("before-ref", null);
        try stream.associateWorkspaceCheckpoints(null, "after-ref");
        try store.finish(turn_id, .completed, "done", &.{});
        var dir = try openDirectory(&store.dir.?, "1");
        defer dir.close();
        const bytes = try readRequired(alloc, &dir, "record.json");
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "checkpoint") == null);
    }
    {
        var resumed = try fixture.reopen();
        defer resumed.deinit(alloc);
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        var detail = try store.loadDetail(turn_id, alloc);
        defer detail.deinit();
        try std.testing.expectEqualStrings("before-ref", detail.snapshot.turns[0].before_checkpoint.?);
        try std.testing.expectEqualStrings("after-ref", detail.snapshot.turns[0].checkpoint.?);
        // Records from earlier branch builds carried the references inline;
        // a torn sidecar must never fail resume.
        var dir = try openDirectory(&store.dir.?, "1");
        defer dir.close();
        var record = store.find(turn_id).?.record;
        record.before_checkpoint = "inline-before";
        record.checkpoint = null;
        var inline_record: std.Io.Writer.Allocating = .init(alloc);
        defer inline_record.deinit();
        try std.json.Stringify.value(record, .{}, &inline_record.writer);
        const without_close = inline_record.written()[0 .. inline_record.written().len - 1];
        const legacy = try std.fmt.allocPrint(alloc, "{s},\"before_checkpoint\":\"inline-before\",\"checkpoint\":null}}", .{without_close});
        defer alloc.free(legacy);
        try io.durableReplaceVerified(alloc, &dir, "record.json", legacy);
        try io.durableReplaceVerified(alloc, &dir, workspace_file, "{\"before_checkpoint\":\"to");
    }
    var resumed = try fixture.reopen();
    defer resumed.deinit(alloc);
    var dir = try openDirectory(&resumed.log.dir, "background/turns/1");
    defer dir.close();
    {
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        var detail = try store.loadDetail(turn_id, alloc);
        defer detail.deinit();
        try std.testing.expectEqualStrings("inline-before", detail.snapshot.turns[0].before_checkpoint.?);
        // Resume moved the inline references into the sidecar, so the next
        // main-shaped save keeps them.
        const main_shaped = try encodeJson(alloc, store.find(turn_id).?.record);
        defer alloc.free(main_shaped);
        try io.durableReplaceVerified(alloc, &dir, "record.json", main_shaped);
    }
    {
        var store = try Store.init(alloc, &resumed, resumed.active_id);
        defer store.deinit();
        var detail = try store.loadDetail(turn_id, alloc);
        defer detail.deinit();
        try std.testing.expectEqualStrings("inline-before", detail.snapshot.turns[0].before_checkpoint.?);
    }
    try io.durableReplaceVerified(alloc, &dir, workspace_file, "garbage");
    var store = try Store.init(alloc, &resumed, resumed.active_id);
    defer store.deinit();
    var detail = try store.loadDetail(turn_id, alloc);
    defer detail.deinit();
    try std.testing.expect(detail.snapshot.turns[0].before_checkpoint == null);
    try std.testing.expectEqualStrings("done", detail.snapshot.turns[0].final_reply);
}
