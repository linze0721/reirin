const std = @import("std");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");
const discovery_projection = @import("session_discovery_projection.zig");
const session_event = @import("session_event.zig");
const session_log = @import("session_log.zig");
const session_display_metadata = @import("session_display_metadata.zig");
const session_replay = @import("session_replay.zig");
const Allocator = std.mem.Allocator;

const authority = @import("session_authority.zig");
const paths = @import("session_store_paths.zig");
const types = @import("session_store_types.zig");

const openSessionFile = authority.openSessionFile;
const sessionDirPath = paths.sessionDirPath;
const DiscoveryCause = types.DiscoveryCause;
const DoctorDiagnostic = types.DoctorDiagnostic;
const DoctorIssueKind = types.DoctorIssueKind;
const SessionSummary = types.SessionSummary;
const StoreContext = types.StoreContext;

pub const DiscoveryMode = enum {
    read_only_list,
    global_read_only_last,
    workspace_writable_last,
};

pub const ReadOnlyCandidate = struct {
    summary: SessionSummary,
    subagent_child: ?bool = null,

    pub fn deinit(self: *ReadOnlyCandidate, alloc: Allocator) void {
        self.summary.deinit(alloc);
        self.* = undefined;
    }
};

pub const WritableCandidate = struct {
    id: []u8,
    workspace_root: []u8,
    updated_at_ms: i64,
    subagent_child: ?bool = null,
    /// A completed or interrupted turn, a context checkpoint, or a recovery
    /// checkpoint bound to the current log. Only computed for the requested
    /// workspace; foreign candidates keep false.
    has_content: bool = false,

    pub fn deinit(self: *WritableCandidate, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.workspace_root);
        self.* = undefined;
    }
};

/// Frees every diagnostic in the list and the list itself. Call once on the
/// slice returned by `Store.inspectForDoctor`.
pub fn freeDoctorDiagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(DoctorDiagnostic),
) void {
    for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
    diagnostics.deinit(alloc);
}

/// Appends one diagnostic for `session_id`; dupes the id so the caller keeps
/// ownership of its slice. `bytes` carries an optional size for size-based kinds.
pub fn appendDoctorDiagnostic(
    diagnostics: *std.ArrayList(DoctorDiagnostic),
    alloc: Allocator,
    session_id: []const u8,
    kind: DoctorIssueKind,
    bytes: ?u64,
) !void {
    const owned_id = try mem_utils.dupe(alloc, session_id);
    errdefer mem_utils.free(alloc, owned_id);
    try diagnostics.append(alloc, .{
        .session_id = owned_id,
        .kind = kind,
        .bytes = bytes,
    });
}

/// Inspects one session directory and appends a diagnostic for the first
/// integrity problem it finds. Fails only on `error.OutOfMemory` from
/// diagnostic allocation; all inspection errors are converted into
/// diagnostics, never propagated.
pub fn inspectDoctorSession(
    ctx: StoreContext,
    alloc: Allocator,
    diagnostics: *std.ArrayList(DoctorDiagnostic),
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
) !void {
    const current = session_log.hasConversationMetadata(alloc, session_dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    if (!current) {
        try appendDoctorDiagnostic(diagnostics, alloc, session_id, .canonical_state_invalid, null);
        return;
    }
    var root = ctx.canonical_root;
    var state = root.loadReadOnly(alloc, session_id, .{}) catch |err| {
        try appendDoctorDiagnostic(
            diagnostics,
            alloc,
            session_id,
            if (err == error.SessionPathUnsafe)
                .unsafe_path
            else
                .canonical_state_invalid,
            null,
        );
        return;
    };
    state.deinit(alloc);
    try inspectDoctorManagedChildren(
        ctx,
        alloc,
        diagnostics,
        session_dir,
        session_id,
    );
}

fn inspectDoctorManagedChildren(
    ctx: StoreContext,
    alloc: Allocator,
    diagnostics: *std.ArrayList(DoctorDiagnostic),
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
) !void {
    const display_path = try sessionDirPath(alloc, ctx.sessions_dir, session_id);
    defer mem_utils.free(alloc, display_path);
    var capability = session_child_store.SessionChildCapability.init(
        alloc,
        session_dir.dir,
        display_path,
        .read_only,
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        try appendDoctorDiagnostic(diagnostics, alloc, session_id, .unsafe_path, null);
        return;
    };
    defer capability.deinit();

    const child_kinds = [_]session_child_store.ManagedChildKind{
        .command_artifacts,
        .browser_artifacts,
        .tool_results,
        .subagent_control,
    };
    for (child_kinds) |kind| {
        var entries = capability.iterate(alloc, kind) catch |err| {
            if (err == error.OutOfMemory) return err;
            try appendDoctorDiagnostic(diagnostics, alloc, session_id, .unsafe_path, null);
            return;
        };
        entries.deinit();
    }
}

/// Classifies a session directory with current conversation metadata into a
/// read-only candidate.
pub fn classifyReadOnlyCandidate(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
) !ReadOnlyCandidate {
    return classifyReadOnlyCandidateWithCancellation(alloc, session_dir, session_id, null);
}

pub fn classifyReadOnlyCandidateCancellable(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    cancelled: *const std.atomic.Value(bool),
) !ReadOnlyCandidate {
    return classifyReadOnlyCandidateWithCancellation(alloc, session_dir, session_id, cancelled);
}

fn classifyReadOnlyCandidateWithCancellation(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    cancelled: ?*const std.atomic.Value(bool),
) !ReadOnlyCandidate {
    if (cancelled) |stop| {
        if (stop.load(.acquire)) return error.Cancelled;
    }
    var metadata = (try session_log.readConversationMetadata(alloc, session_dir)) orelse
        return error.UnsupportedSessionSchema;
    defer metadata.deinit();
    return classifyConversationCandidate(alloc, session_dir, session_id, metadata.value, cancelled);
}

fn classifyConversationCandidate(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    metadata: session_codec.SessionMetadata,
    cancelled: ?*const std.atomic.Value(bool),
) !ReadOnlyCandidate {
    if (!std.mem.eql(u8, metadata.id, session_id)) {
        return error.InvalidSessionFormat;
    }

    var conversation_seq: ?u64 = 0;
    var projected = try discovery_projection.load(alloc, session_dir);
    defer if (projected) |*value| value.deinit();
    var candidate = if (projected) |parsed| blk: {
        const value = parsed.value;
        conversation_seq = value.last_seq;
        break :blk try buildConversationCandidate(alloc, metadata, value.history_len, value.has_checkpoint or value.log.revision != null, value.log.mtime_ns, value.preview);
    } else blk: {
        const selected = try @import("session_tree.zig").pin_events(session_dir, .read_only);
        defer selected.file.close(io_mod.getIo());
        break :blk try classifyPinnedConversationCandidate(alloc, selected, metadata, cancelled, &conversation_seq);
    };
    errdefer candidate.deinit(alloc);
    if (cancelled) |stop| {
        if (stop.load(.acquire)) return error.Cancelled;
    }
    if (try recoveryCheckpointStat(session_dir)) |stat| {
        const seq = conversation_seq orelse return candidate;
        var recovery = try loadDiscoveryRecoveryCheckpoint(alloc, session_dir, seq, candidate.summary.hasResumableContent());
        defer if (recovery) |*checkpoint| checkpoint.deinit(alloc);
        if (recovery) |checkpoint| {
            candidate.summary.has_checkpoint = true;
            candidate.summary.updated_at_ms = @max(candidate.summary.updated_at_ms, modifiedAtMs(stat));
            if (candidate.summary.history_len == 0) {
                var display = try session_display_metadata.deriveFromHistory(alloc, &.{checkpoint.interruptedTurn()});
                defer display.deinit(alloc);
                if (candidate.summary.title == null) {
                    candidate.summary.title = display.title;
                    display.title = &.{};
                }
                candidate.summary.preview = display.preview;
                display.preview = null;
                candidate.summary.display_metadata_present = display.present;
            }
        }
    }
    return candidate;
}

fn classifyPinnedConversationCandidate(
    alloc: Allocator,
    selected: @import("session_tree.zig").PinnedEvents,
    metadata: session_codec.SessionMetadata,
    cancelled: ?*const std.atomic.Value(bool),
    conversation_seq: *?u64,
) !ReadOnlyCandidate {
    const event_stat = try selected.file.stat(io_mod.getIo());
    if (event_stat.kind != .file or event_stat.nlink > 1) {
        return error.SessionPathUnsafe;
    }
    var progress: discovery_projection.Progress = .{};
    conversation_seq.* = 0;
    progress.has_checkpoint = selected.revision != null;
    if (event_stat.size > 0) {
        var offset: u64 = 0;
        var buffer: [8192]u8 = undefined;
        var reader = selected.file.reader(io_mod.getIo(), &buffer);
        while (offset < event_stat.size) {
            const read = session_replay.readBufferedLine(alloc, &reader, event_stat.size, cancelled);
            const line = read catch |err| switch (err) {
                error.TruncatedEventFrame => {
                    conversation_seq.* = null;
                    break;
                },
                else => return err,
            } orelse break;
            defer mem_utils.free(alloc, line.bytes);
            var decoded = try session_event.decodeConversationFrame(alloc, line.bytes);
            defer decoded.deinit();
            observeConversationSequence(conversation_seq, decoded.value.seq);
            progress.observe(decoded.value.event);
            offset = line.next_offset;
        }
    }
    return buildConversationCandidate(alloc, metadata, progress.history_len, progress.has_checkpoint, event_stat.mtime.nanoseconds, progress.previewText());
}

fn buildConversationCandidate(
    alloc: Allocator,
    metadata: session_codec.SessionMetadata,
    history_len: usize,
    has_checkpoint: bool,
    mtime_ns: i96,
    preview: ?[]const u8,
) !ReadOnlyCandidate {
    const language = session.ConversationLanguage.fromSlice(metadata.conversation_language) catch return error.InvalidSessionFormat;

    const id = try mem_utils.dupe(alloc, metadata.id);
    errdefer mem_utils.free(alloc, id);
    const origin = try mem_utils.dupe(alloc, metadata.origin_workspace_root);
    errdefer mem_utils.free(alloc, origin);
    const workspace = try mem_utils.dupe(alloc, metadata.workspace_root);
    errdefer mem_utils.free(alloc, workspace);
    const title = if (metadata.title) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (title) |value| mem_utils.free(alloc, value);
    const preview_copy = if (preview) |value| try mem_utils.dupe(alloc, value) else null;
    return .{
        .summary = .{
            .id = id,
            .workspace_root = workspace,
            .origin_workspace_root = origin,
            .title = title,
            .preview = preview_copy,
            .display_metadata_present = preview_copy != null,
            .created_at_ms = metadata.created_at_ms,
            .updated_at_ms = if (history_len == 0 and !has_checkpoint)
                metadata.updated_at_ms
            else
                @max(
                    metadata.updated_at_ms,
                    std.math.cast(
                        i64,
                        @divFloor(mtime_ns, std.time.ns_per_ms),
                    ) orelse std.math.maxInt(i64),
                ),
            .conversation_language = language,
            .history_len = history_len,
            .has_checkpoint = has_checkpoint,
        },
        .subagent_child = metadata.subagent_child,
    };
}

fn recoveryCheckpointStat(session_dir: *io_mod.VerifiedDir) !?std.Io.File.Stat {
    const stat = session_dir.dir.statFile(io_mod.getIo(), "recovery.json", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.SessionPathUnsafe;
    return stat;
}

fn modifiedAtMs(stat: std.Io.File.Stat) i64 {
    return std.math.cast(i64, @divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)) orelse std.math.maxInt(i64);
}

fn observeConversationSequence(last: *?u64, next: u64) void {
    const prior = last.* orelse return;
    last.* = if (prior < std.math.maxInt(u64) and next == prior + 1) next else null;
}

fn loadDiscoveryRecoveryCheckpoint(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    conversation_seq: u64,
    has_content: bool,
) !?session_codec.RecoveryCheckpoint {
    return session_log.loadConversationRecoveryCheckpoint(alloc, session_dir, conversation_seq) catch |err| switch (err) {
        // A broken advisory sidecar must not hide already committed history.
        error.InvalidRecoveryCheckpoint, error.InvalidSessionFormat => if (has_content) null else return err,
        else => return err,
    };
}

/// Reads only the facts needed for writable latest selection. Caller owns the candidate.
pub fn writable_conversation_candidate(
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    metadata: session_codec.SessionMetadata,
    workspace_root: []const u8,
) !WritableCandidate {
    if (!std.mem.eql(u8, metadata.id, session_id)) return error.InvalidSessionFormat;
    var updated_at_ms = metadata.updated_at_ms;
    var has_content = false;
    if (std.mem.eql(u8, metadata.workspace_root, workspace_root)) {
        const recovery_stat = try recoveryCheckpointStat(session_dir);
        var file = try openSessionFile(session_dir, "events.jsonl", .read_only);
        defer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        var offset: u64 = 0;
        var conversation_seq: ?u64 = 0;
        var buffer: [8192]u8 = undefined;
        var reader = file.reader(io_mod.getIo(), &buffer);
        while (offset < stat.size) {
            const line = session_replay.readBufferedLine(alloc, &reader, stat.size, null) catch |err| switch (err) {
                error.TruncatedEventFrame => {
                    conversation_seq = null;
                    break;
                },
                else => return err,
            } orelse break;
            defer mem_utils.free(alloc, line.bytes);
            var decoded = try session_event.decodeConversationFrame(alloc, line.bytes);
            defer decoded.deinit();
            observeConversationSequence(&conversation_seq, decoded.value.seq);
            switch (decoded.value.event) {
                .turn_completed, .interrupted, .context_checkpoint => {
                    has_content = true;
                    updated_at_ms = @max(updated_at_ms, modifiedAtMs(stat));
                    // Only a present recovery sidecar needs the final sequence.
                    if (recovery_stat == null) break;
                },
                else => {},
            }
            offset = line.next_offset;
        }
        if (recovery_stat) |checkpoint_stat| {
            if (conversation_seq) |seq| {
                var recovery = try loadDiscoveryRecoveryCheckpoint(alloc, session_dir, seq, has_content);
                defer if (recovery) |*checkpoint| checkpoint.deinit(alloc);
                if (recovery != null) {
                    has_content = true;
                    updated_at_ms = @max(updated_at_ms, modifiedAtMs(checkpoint_stat));
                }
            }
        }
    }
    var candidate = try dupeWritableCandidate(alloc, metadata.id, metadata.workspace_root, updated_at_ms);
    candidate.subagent_child = metadata.subagent_child;
    candidate.has_content = has_content;
    return candidate;
}

test "recovery-only discovery validates sequence binding and ranks checkpoint activity" {
    // These assertions inspect visible generations and sidecar binding, not
    // crash durability; retain real files while removing physical sync latency.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var root = try session_log.Root.initFromHome(alloc, home, .writable);
    defer root.deinit(alloc);
    var writer = try root.startConversationSession(alloc, .{
        .id = @constCast("recovery-discovery"),
        .origin_workspace_root = home,
        .workspace_root = home,
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    }, .{});
    defer writer.deinit(alloc);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("Recover the first request\nKeep the user steering") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    var missing = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer missing.deinit(alloc);
    try std.testing.expect(!missing.summary.hasResumableContent());
    var empty_metadata = (try session_log.readConversationMetadata(alloc, &writer.log.dir)).?;
    defer empty_metadata.deinit();
    var empty_rank = try writable_conversation_candidate(alloc, &writer.log.dir, writer.active_id, empty_metadata.value, home);
    defer empty_rank.deinit(alloc);
    try std.testing.expect(!empty_rank.has_content);
    _ = try writer.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 2);
    var candidate = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer candidate.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), candidate.summary.history_len);
    try std.testing.expect(candidate.summary.has_checkpoint);
    try std.testing.expect(candidate.summary.hasResumableContent());
    try std.testing.expectEqualStrings("Recover the first request", candidate.summary.title.?);
    try std.testing.expectEqualStrings(checkpoint.user.text, candidate.summary.preview.?);
    const stat = try writer.log.dir.dir.statFile(std.testing.io, "recovery.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(i64, @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms))), candidate.summary.updated_at_ms);
    try std.testing.expectEqual(@as(u64, 0), try writer.conversation_writer.file.length(std.testing.io));
    var metadata = (try session_log.readConversationMetadata(alloc, &writer.log.dir)).?;
    defer metadata.deinit();
    var ranked = try writable_conversation_candidate(alloc, &writer.log.dir, writer.active_id, metadata.value, home);
    defer ranked.deinit(alloc);
    try std.testing.expectEqual(candidate.summary.updated_at_ms, ranked.updated_at_ms);
    try std.testing.expect(ranked.has_content);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, dir: *io_mod.VerifiedDir, id: []const u8) !void {
            var value = try classifyReadOnlyCandidate(a, dir, id);
            defer value.deinit(a);
            try std.testing.expect(value.summary.has_checkpoint);
        }
    }.check, .{ &writer.log.dir, writer.active_id });

    const bytes = try session_codec.encodeRecoveryCheckpoint(alloc, checkpoint);
    defer alloc.free(bytes);
    const future = try std.fmt.allocPrint(alloc, "{{\"conversation_seq\":1,\"checkpoint\":{s}}}\n", .{bytes});
    defer alloc.free(future);
    for ([_][]const u8{ "invalid", "{\"conversation_seq\":0,\"checkpoint\":{}}", future }) |invalid| {
        try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "recovery.json", invalid);
        try std.testing.expectError(error.InvalidRecoveryCheckpoint, classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id));
        try std.testing.expectError(error.InvalidRecoveryCheckpoint, writable_conversation_candidate(alloc, &writer.log.dir, writer.active_id, metadata.value, home));
    }
    // A valid sidecar from an earlier sequence is not durable content for the
    // current log, even when no turn has completed there either.
    _ = try writer.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 3);
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "events.jsonl", "{\"schema_version\":1");
    var truncated = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer truncated.deinit(alloc);
    try std.testing.expect(!truncated.summary.hasResumableContent());
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "events.jsonl", session_event.testFrame(1, 1, "\"user\":{\"text\":\"unfinished\"}"));
    var stale = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer stale.deinit(alloc);
    try std.testing.expect(!stale.summary.hasResumableContent());
    try std.testing.expectEqual(@as(i64, 1), stale.summary.updated_at_ms);
    try writer.log.dir.dir.deleteFile(std.testing.io, "recovery.json");
    var removed = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer removed.deinit(alloc);
    try std.testing.expect(!removed.summary.hasResumableContent());
    const completed =
        session_event.testFrame(1, 1, "\"user\":{\"text\":\"saved request\"}") ++
        session_event.testFrame(2, 1, "\"assistant\":{\"text\":\"saved answer\"}") ++
        session_event.testFrame(3, 1, "\"turn_completed\":{}");
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "events.jsonl", completed);
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "recovery.json", "invalid checkpoint");
    var retained = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer retained.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), retained.summary.history_len);
    try std.testing.expect(retained.summary.hasResumableContent());
    try std.testing.expect(!retained.summary.has_checkpoint);
    var retained_rank = try writable_conversation_candidate(alloc, &writer.log.dir, writer.active_id, metadata.value, home);
    defer retained_rank.deinit(alloc);
    try std.testing.expectEqual(retained.summary.updated_at_ms, retained_rank.updated_at_ms);
    try std.testing.expect(retained_rank.has_content);
    try writer.log.dir.dir.deleteFile(std.testing.io, "recovery.json");
    try writer.log.dir.dir.createDir(std.testing.io, "recovery.json", io_mod.private_dir_permissions);
    try std.testing.expectError(error.SessionPathUnsafe, classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id));
    try writer.log.dir.dir.deleteDir(std.testing.io, "recovery.json");
    if (@import("builtin").os.tag != .windows) {
        try writer.log.dir.dir.symLink(std.testing.io, "session.json", "recovery.json", .{});
        try std.testing.expectError(error.SessionPathUnsafe, classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id));
    }
}

test "session tree discovery counts one pinned generation after publication and reclamation" {
    // Descriptor pinning and reclamation do not depend on physical disk flushes.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const tree_mod = @import("session_tree.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var root = try session_log.Root.initFromHome(alloc, home, .writable);
    defer root.deinit(alloc);
    var writer = try root.startConversationSession(alloc, .{
        .id = @constCast("pinned-discovery"),
        .origin_workspace_root = home,
        .workspace_root = home,
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = @import("../shared/types.zig").ReasoningEffort.literal("auto"), .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    }, .{});
    defer writer.deinit(alloc);
    for ([_][]const u8{ "first", "second with longer content" }) |text| {
        const turn = try session.makeAssistantTurn(alloc, text, text);
        defer session.freeHistoryTurn(alloc, turn);
        _ = try writer.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = session.ConversationLanguage.literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 2);
    }
    try writer.setTreeLabel(alloc, 2, "first");
    const old_bytes = blk: {
        var file = try writer.log.dir.dir.openFile(std.testing.io, discovery_projection.file_name, .{});
        defer file.close(std.testing.io);
        break :blk try io_mod.readFileToEnd(alloc, &file, 4096);
    };
    defer alloc.free(old_bytes);
    const pinned = try tree_mod.pin_events(&writer.log.dir, .read_only);
    defer pinned.file.close(std.testing.io);
    var metadata = (try session_log.readConversationMetadata(alloc, &writer.log.dir)).?;
    defer metadata.deinit();
    var prepared = try writer.prepareTreeNavigation(alloc, 2);
    defer prepared.deinit(alloc);
    var selection = try writer.commitTreeNavigation(alloc, &prepared);
    defer selection.deinit(alloc);
    try writer.setTreeLabel(alloc, 2, "renamed");
    try std.testing.expectEqual(@as(u64, 0), (try pinned.file.stat(std.testing.io)).nlink);
    var prior_seq: ?u64 = 0;
    var prior = try classifyPinnedConversationCandidate(alloc, pinned, metadata.value, null, &prior_seq);
    defer prior.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), prior.summary.history_len);
    var current = try classifyConversationCandidate(alloc, &writer.log.dir, writer.active_id, metadata.value, null);
    defer current.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), current.summary.history_len);
    try std.testing.expectEqualStrings("first", current.summary.preview.?);

    var published = (try discovery_projection.load(alloc, &writer.log.dir)).?;
    defer published.deinit();
    try std.testing.expectEqual(@as(usize, 1), published.value.history_len);

    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, discovery_projection.file_name, old_bytes);
    try std.testing.expectEqual(null, try discovery_projection.load(alloc, &writer.log.dir));
    var rebuilt = try classifyReadOnlyCandidate(alloc, &writer.log.dir, writer.active_id);
    defer rebuilt.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.summary.history_len);
    try std.testing.expectEqualStrings("first", rebuilt.summary.preview.?);
}

/// Projects a durable session state into the lightweight `SessionSummary`
/// returned by listing APIs. Allocates owned copies of the id and roots.
pub fn summaryFromState(
    alloc: Allocator,
    state: session_codec.DurableSessionState,
) !SessionSummary {
    const id = try mem_utils.dupe(alloc, state.id);
    errdefer mem_utils.free(alloc, id);
    const origin_workspace_root = try mem_utils.dupe(alloc, state.origin_workspace_root);
    errdefer mem_utils.free(alloc, origin_workspace_root);
    const workspace_root = try mem_utils.dupe(alloc, state.workspace_root);
    errdefer mem_utils.free(alloc, workspace_root);
    var display = try session_display_metadata.deriveFromHistory(alloc, state.history);
    errdefer display.deinit(alloc);

    return .{
        .id = id,
        .workspace_root = workspace_root,
        .origin_workspace_root = origin_workspace_root,
        .title = display.title,
        .preview = display.preview,
        .display_metadata_present = display.present,
        .created_at_ms = state.created_at_ms,
        .updated_at_ms = state.updated_at_ms,
        .conversation_language = state.conversation_language,
        .history_len = state.history.len,
    };
}

/// Constructs a writable candidate, taking owned copies of the id and
/// workspace root from caller-provided slices.
pub fn dupeWritableCandidate(
    alloc: Allocator,
    id_source: []const u8,
    workspace_source: []const u8,
    updated_at_ms: i64,
) !WritableCandidate {
    const id = try mem_utils.dupe(alloc, id_source);
    errdefer mem_utils.free(alloc, id);
    const workspace_root = try mem_utils.dupe(alloc, workspace_source);
    return .{
        .id = id,
        .workspace_root = workspace_root,
        .updated_at_ms = updated_at_ms,
    };
}

/// Orders writable candidates: newer `updated_at_ms` wins, ties broken by
/// descending id. Used to select the most recent writable session.
pub fn writableCandidateNewer(
    candidate: WritableCandidate,
    current: WritableCandidate,
) bool {
    if (candidate.updated_at_ms != current.updated_at_ms) {
        return candidate.updated_at_ms > current.updated_at_ms;
    }
    return std.mem.order(u8, candidate.id, current.id) == .gt;
}

/// Emits one structured trace line for the candidate a discovery pass selected.
pub fn logDiscoverySelected(mode: DiscoveryMode, session_id: []const u8) void {
    telemetry.log(.info, "core", .{}, "session discovery mode={s} selected id={s}", .{ @tagName(mode), session_id });
}

/// Logs a discovery exclusion, mapping the error to a `DiscoveryCause`.
pub fn logDiscoveryError(mode: DiscoveryMode, session_id: []const u8, err: anyerror) void {
    telemetry.log(.warn, "core", .{}, "session discovery mode={s} cause={s} id={s} error={s}", .{
        @tagName(mode),
        @tagName(discoveryCause(err)),
        session_id,
        @errorName(err),
    });
}

fn discoveryCause(err: anyerror) DiscoveryCause {
    return switch (err) {
        error.SessionNotFound => .missing_manifest,
        error.UnsupportedSessionSchema => .unsupported_schema,
        error.SessionPathUnsafe, error.DurablePathUnsafe => .unsafe_path,
        else => .invalid_manifest,
    };
}
