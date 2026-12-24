const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const core_types = @import("../shared/types.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const artifact_digest = @import("artifact_digest.zig");
const command_replay_store = @import("command_replay_store.zig");
const result_store = @import("result_store.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_child_store = @import("session_child_store.zig");
const session_event = @import("session_event.zig");
const session_layout = @import("session_layout.zig");
const session_log = @import("session_log.zig");
const session_tree = @import("session_tree.zig");

pub const ForkResult = struct {
    writable: session_log.LoadedWritableSession,
    navigation: session_tree.Navigation,

    pub fn deinit(self: *ForkResult, alloc: std.mem.Allocator) void {
        self.navigation.deinit(alloc);
        self.writable.deinit(alloc);
        self.* = undefined;
    }
};
const session_usage = @import("session_usage.zig");
const session_usage_sidecar = @import("session_usage_sidecar.zig");
const session_user_meta = @import("session_user_meta.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const Allocator = std.mem.Allocator;

const authority_module = @import("session_authority.zig");
const discovery = @import("session_discovery.zig");
const paths = @import("session_store_paths.zig");
const store_types = @import("session_store_types.zig");
const summary_codec = @import("session_summary_codec.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const openSessionFile = authority_module.openSessionFile;
const DiscoveryMode = discovery.DiscoveryMode;
const ReadOnlyCandidate = discovery.ReadOnlyCandidate;
const WritableCandidate = discovery.WritableCandidate;
const appendDoctorDiagnostic = discovery.appendDoctorDiagnostic;
const classifyReadOnlyCandidate = discovery.classifyReadOnlyCandidate;
const freeDoctorDiagnostics = discovery.freeDoctorDiagnostics;
const inspectDoctorSession = discovery.inspectDoctorSession;
const logDiscoveryError = discovery.logDiscoveryError;
const logDiscoverySelected = discovery.logDiscoverySelected;
const summaryFromState = discovery.summaryFromState;
const writableCandidateNewer = discovery.writableCandidateNewer;
const recovery_staging_dir = "recovery+staging";
const recovery_staging_lock_file = "recovery-staging.lock";
const usage_recovery_dir = profile_paths.usage_recovery_dir_name;
const usage_recovery_marker_prefix = "v1 ";
const max_usage_recovery_marker_bytes =
    usage_recovery_marker_prefix.len + 20 + 1;
const max_usage_recovery_sessions: usize = 512;
const normalizeWorkspaceRoot = paths.normalizeWorkspaceRoot;
pub const sessionDirPath = paths.sessionDirPath;
const sessionJsonPath = paths.sessionJsonPath;
pub const validateSessionId = paths.validateSessionId;
const validateWorkspaceRoot = paths.validateWorkspaceRoot;
pub const generateSessionId = paths.generateSessionId;
pub const DiscoveryCause = store_types.DiscoveryCause;
pub const DoctorDiagnostic = store_types.DoctorDiagnostic;
pub const DoctorInspectionResult = store_types.DoctorInspectionResult;
const DoctorInspectionOptions = store_types.DoctorInspectionOptions;
pub const DoctorIssueKind = store_types.DoctorIssueKind;
pub const LoadedWritableSession = store_types.LoadedWritableSession;

pub const UsageRecoverySession = struct {
    id: []u8,
    protected_updated_at_ms: ?i64,
    marker_modified_at_ns: i128 = 0,

    pub fn deinit(self: *UsageRecoverySession, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        self.* = undefined;
    }
};

pub const UsageRecoveryCheckpoint = struct {
    recovery_pending: bool,
    timestamp_ms: i64,
};

pub fn imageSnapshotStorageDir(
    alloc: Allocator,
    sessions_dir: ?[]const u8,
    session_id: ?[]const u8,
    temp_dir: *?[]u8,
) ![]u8 {
    if ((sessions_dir == null) != (session_id == null)) return error.InvalidSessionSnapshotOwner;
    if (sessions_dir) |root| {
        const durable_dir = try sessionDirPath(alloc, root, session_id.?);
        defer mem_utils.free(alloc, durable_dir);
        return std.fs.path.join(alloc, &.{ durable_dir, "images" });
    }
    if (temp_dir.* == null) {
        temp_dir.* = try image_attachments.createTempSnapshotDir(alloc);
    }
    return mem_utils.dupe(alloc, temp_dir.*.?);
}
pub const ReadOnlyDetail = store_types.ReadOnlyDetail;
pub const ResumeOptions = store_types.ResumeOptions;
pub const ResumeTarget = store_types.ResumeTarget;
pub const SessionRecoveryResult = store_types.SessionRecoveryResult;
pub const SessionSummary = store_types.SessionSummary;
pub const SessionSource = store_types.SessionSource;
pub const HistoryPage = store_types.HistoryPage;

pub const LoadHistoryPageError = error{
    OutOfMemory,
    InvalidSessionId,
    InvalidHistoryPageLimit,
    InvalidHistoryPageCursor,
    StaleHistoryPageCursor,
    SessionNotFound,
    SessionPathUnsafe,
    SessionStoreUnavailable,
    UnsupportedSessionFormat,
    CorruptSession,
};

const ConversationHistoryPageCursor = struct {
    session_id: []const u8,
    history_len: usize,
    start: usize,
    tree_revision: u64 = 0,
};

fn parseConversationHistoryPageCursor(
    raw: []const u8,
) LoadHistoryPageError!ConversationHistoryPageCursor {
    if (raw.len == 0 or raw.len > 512) return error.InvalidHistoryPageCursor;
    var fields = std.mem.splitScalar(u8, raw, ':');
    const version = fields.next() orelse return error.InvalidHistoryPageCursor;
    if (!std.mem.eql(u8, version, "v3") and !std.mem.eql(u8, version, "v4")) return error.InvalidHistoryPageCursor;
    const tree_revision = if (std.mem.eql(u8, version, "v4"))
        std.fmt.parseInt(u64, fields.next() orelse return error.InvalidHistoryPageCursor, 10) catch return error.InvalidHistoryPageCursor
    else
        0;
    const session_id = fields.next() orelse return error.InvalidHistoryPageCursor;
    const history_len = std.fmt.parseInt(
        usize,
        fields.next() orelse return error.InvalidHistoryPageCursor,
        10,
    ) catch return error.InvalidHistoryPageCursor;
    const start = std.fmt.parseInt(
        usize,
        fields.next() orelse return error.InvalidHistoryPageCursor,
        10,
    ) catch return error.InvalidHistoryPageCursor;
    if (fields.next() != null or start > history_len) {
        return error.InvalidHistoryPageCursor;
    }
    validateSessionId(session_id) catch return error.InvalidHistoryPageCursor;
    return .{
        .session_id = session_id,
        .history_len = history_len,
        .start = start,
        .tree_revision = tree_revision,
    };
}

fn formatConversationHistoryPageCursor(
    buffer: []u8,
    cursor: ConversationHistoryPageCursor,
) ![]u8 {
    if (cursor.tree_revision != 0) return std.fmt.bufPrint(buffer, "v4:{d}:{s}:{d}:{d}", .{ cursor.tree_revision, cursor.session_id, cursor.history_len, cursor.start });
    return std.fmt.bufPrint(buffer, "v3:{s}:{d}:{d}", .{
        cursor.session_id,
        cursor.history_len,
        cursor.start,
    });
}

fn latestCheckpointHistoryIndex(history: []const session.HistoryTurn) usize {
    var result: usize = 0;
    for (history, 0..) |turn, index| {
        if (turn == .compacted_summary) result = index;
    }
    return result;
}

fn mapHistoryPageLoadError(err: anyerror) LoadHistoryPageError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSessionId => error.InvalidSessionId,
        error.SessionNotFound => error.SessionNotFound,
        error.SessionPathUnsafe => error.SessionPathUnsafe,
        error.StaleHistoryPageCursor => error.StaleHistoryPageCursor,
        error.UnsupportedSessionFormat, error.UnsupportedSessionSchema => error.UnsupportedSessionFormat,
        error.InvalidSessionFormat,
        error.InvalidDurableField,
        error.InvalidDurableBytes,
        error.InvalidSessionIndex,
        => error.CorruptSession,
        // `loadReadOnly` intentionally has an inferred upstream error set.
        // Its uncategorized I/O and replay failures are unavailable storage,
        // never evidence that the committed session itself is corrupt.
        else => error.SessionStoreUnavailable,
    };
}

const HistoryPageWindow = struct {
    start: usize,
    end: usize,
};

fn selectHistoryPageWindow(history_len: usize, exclusive_end: usize, limit: usize) HistoryPageWindow {
    std.debug.assert(exclusive_end <= history_len);
    return .{ .start = exclusive_end -| limit, .end = exclusive_end };
}
pub const OpenSubagentControlError = error{
    OutOfMemory,
    InvalidSessionId,
    SessionNotFound,
    SessionPathUnsafe,
    SessionStoreUnavailable,
    PrivateStatePermissionsUnsupported,
    SessionChildStoreFailed,
};
pub const SubagentBootstrapMetadata = struct {
    name: []u8,
    preferences: session_codec.DurableSessionPreferences,

    pub fn deinit(self: *SubagentBootstrapMetadata, alloc: Allocator) void {
        mem_utils.free(alloc, self.name);
        self.preferences.deinit(alloc);
        self.* = undefined;
    }
};
pub const ResumableSessionContinuation = store_types.ResumableSessionContinuation;
pub const ResumableSessionPage = store_types.ResumableSessionPage;
pub const SessionListScope = store_types.SessionListScope;
pub const SessionListPage = store_types.SessionListPage;
pub const session_list_default_limit: usize = 100;
pub const session_list_max_limit: usize = 100;
pub const ListWorkspacePageError = error{
    OutOfMemory,
    InvalidSessionListLimit,
    SessionStoreUnavailable,
};
const ResumableSessionScope = enum {
    all_workspaces,
    current_workspace,
};
const StoreContext = store_types.StoreContext;
const freeSummaries = summary_codec.freeSummaries;
const resumablePageFromSummaries = summary_codec.resumablePageFromSummaries;
const sessionListPageFromSummaries = summary_codec.sessionListPageFromSummaries;
const sortSummariesNewestFirst = summary_codec.sortSummariesNewestFirst;

const SessionSummaryScan = struct {
    summaries: std.ArrayList(SessionSummary) = .empty,
    skipped_invalid: usize = 0,

    fn deinit(self: *SessionSummaryScan, alloc: Allocator) void {
        freeSummaries(alloc, &self.summaries);
        self.* = undefined;
    }
};

/// Borrows its store's directory handles. The caller owns each returned candidate.
pub const CandidateIterator = struct {
    store: Store,
    entries: ?std.Io.Dir.Iterator,
    mode: DiscoveryMode = .read_only_list,
    skipped_invalid: usize = 0,

    pub fn next(self: *CandidateIterator, alloc: Allocator) !?ReadOnlyCandidate {
        while (try self.nextName(null)) |name| {
            return self.store.readOnlyCandidate(alloc, name, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    logDiscoveryError(self.mode, name, err);
                    self.skipped_invalid += 1;
                    continue;
                },
            };
        }
        return null;
    }

    /// Returns an owned ID; callers sharing an iterator must serialize advancement.
    pub fn nextId(
        self: *CandidateIterator,
        alloc: Allocator,
        cancelled: ?*const std.atomic.Value(bool),
    ) !?[]u8 {
        const name = (try self.nextName(cancelled)) orelse return null;
        return try mem_utils.dupe(alloc, name);
    }

    fn nextName(self: *CandidateIterator, cancelled: ?*const std.atomic.Value(bool)) !?[]const u8 {
        if (cancelled) |stop| {
            if (stop.load(.acquire)) return error.Cancelled;
        }
        const entries = if (self.entries) |*value| value else return null;
        while (true) {
            if (cancelled) |stop| {
                if (stop.load(.acquire)) return error.Cancelled;
            }
            const entry = (try entries.next(io_mod.getIo())) orelse return null;
            if (entry.kind != .directory) continue;
            validateSessionId(entry.name) catch continue;
            return entry.name;
        }
    }
};

fn retainWorkspaceSummaries(alloc: Allocator, summaries: *std.ArrayList(SessionSummary), workspace_root: []const u8) void {
    var write_index: usize = 0;
    for (summaries.items, 0..) |*summary, read_index| {
        const summary_workspace = summary.workspace_root orelse {
            summary.deinit(alloc);
            continue;
        };
        if (!std.mem.eql(u8, summary_workspace, workspace_root)) {
            summary.deinit(alloc);
            continue;
        }
        if (write_index != read_index) summaries.items[write_index] = summary.*;
        write_index += 1;
    }
    summaries.items.len = write_index;
}

pub const default_resume_page_limit: usize = 10;

fn openUsageRecoveryProfileRoot(
    home_path: []const u8,
) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home = try std.Io.Dir.openDirAbsolute(zio, home_path, .{
        .iterate = true,
    });
    defer home.close(zio);
    var profile = home.openDir(zio, profile_paths.root_dir_name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.InvalidUsageRecoveryIndex,
        else => return err,
    };
    errdefer profile.close(zio);
    const stat = try profile.stat(zio);
    if (stat.kind != .directory or
        (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700))
    {
        return error.InvalidUsageRecoveryIndex;
    }
    return .{ .dir = profile };
}

fn openUsageRecoveryDir(
    home_path: []const u8,
) !?io_mod.VerifiedDir {
    var profile = try openUsageRecoveryProfileRoot(home_path) orelse return null;
    defer profile.close();
    var dir = profile.dir.openDir(io_mod.getIo(), usage_recovery_dir, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.InvalidUsageRecoveryIndex,
        else => return err,
    };
    errdefer dir.close(io_mod.getIo());
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory or
        (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700))
    {
        return error.InvalidUsageRecoveryIndex;
    }
    return .{ .dir = dir };
}

fn validateUsageRecoveryMarker(
    recovery: *const io_mod.VerifiedDir,
    session_id: []const u8,
) !?i64 {
    var marker = io_mod.openFileNoFollow(recovery.dir, session_id, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.UsageRecoveryMarkerNotFound,
        else => return error.InvalidUsageRecoveryIndex,
    };
    defer marker.close(io_mod.getIo());
    const stat = try marker.stat(io_mod.getIo());
    if (stat.kind != .file or
        stat.nlink != 1 or
        stat.size == 0 or
        stat.size > max_usage_recovery_marker_bytes or
        (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600))
    {
        return error.InvalidUsageRecoveryIndex;
    }
    var bytes: [max_usage_recovery_marker_bytes]u8 = undefined;
    const marker_len: usize = @intCast(stat.size);
    const read = marker.readPositionalAll(
        io_mod.getIo(),
        bytes[0..marker_len],
        0,
    ) catch return error.InvalidUsageRecoveryIndex;
    if (read != marker_len) {
        return error.InvalidUsageRecoveryIndex;
    }
    const marker_bytes = bytes[0..marker_len];
    if (!std.mem.startsWith(
        u8,
        marker_bytes,
        usage_recovery_marker_prefix,
    ) or !std.mem.endsWith(u8, marker_bytes, "\n")) {
        return error.InvalidUsageRecoveryIndex;
    }
    const timestamp_bytes = marker_bytes[usage_recovery_marker_prefix.len .. marker_bytes.len - 1];
    if (timestamp_bytes.len == 0) return error.InvalidUsageRecoveryIndex;
    const timestamp_ms = std.fmt.parseInt(
        i64,
        timestamp_bytes,
        10,
    ) catch return error.InvalidUsageRecoveryIndex;
    if (timestamp_ms < 0) return error.InvalidUsageRecoveryIndex;
    return timestamp_ms;
}

const TestBoundary = enum { navigation_prepared, navigation_editor_resolving, history_revision_sampled, history_classified };
const TestHooks = struct {
    context: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, TestBoundary) anyerror!void = null,

    fn observe(self: TestHooks, point: TestBoundary) !void {
        if (self.callback) |callback| try callback(self.context, point);
    }
};

pub const Store = struct {
    test_hooks: if (builtin.is_test) TestHooks else void = if (builtin.is_test) .{} else {},
    sessions_dir: []u8,
    home_dir: []u8,
    workspace_root: []u8,
    canonical_root: session_log.Root,
    // How many sessions one resume page yields before flagging `has_more`.
    // Carried on the value so it propagates through the by-value page chain;
    // the UI sets it from the visible screen height.
    resume_page_limit: usize = default_resume_page_limit,

    /// Narrow, copyable view of this store for the discovery helpers,
    /// so they depend on `StoreContext` instead of the full facade.
    fn ctx(self: Store) StoreContext {
        return .{
            .sessions_dir = self.sessions_dir,
            .home_dir = self.home_dir,
            .workspace_root = self.workspace_root,
            .canonical_root = self.canonical_root,
        };
    }

    /// Opens a writable store rooted at `$HOME`, creating the layout if needed.
    pub fn init(alloc: Allocator, workspace_root: []const u8) !Store {
        const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
        return initWithHome(alloc, home, workspace_root, true);
    }

    /// Opens a read-only store rooted at `$HOME`; never creates layout.
    pub fn initReadOnly(alloc: Allocator, workspace_root: []const u8) !Store {
        const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
        return initWithHome(alloc, home, workspace_root, false);
    }

    /// Read-only store with an injected home directory (tests / non-HOME callers).
    pub fn initReadOnlyFromHome(
        alloc: Allocator,
        home_dir: []const u8,
        workspace_root: []const u8,
    ) !Store {
        return initWithHome(alloc, home_dir, workspace_root, false);
    }

    /// Opens the store using an injected home directory for tests.
    /// Writable store with an injected home directory (tests).
    pub fn initFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Store {
        return initWithHome(alloc, home_dir, workspace_root, true);
    }

    /// Frees store path strings.
    /// Frees the store path strings and the canonical root.
    pub fn deinit(self: *Store, alloc: Allocator) void {
        self.canonical_root.deinit(alloc);
        mem_utils.free(alloc, self.sessions_dir);
        mem_utils.free(alloc, self.home_dir);
        mem_utils.free(alloc, self.workspace_root);
        self.* = undefined;
    }

    /// Returns an owned ID, or null when this workspace has no remembered selection.
    /// Reading never creates profile state or enumerates sessions.
    pub fn readRememberedSessionId(self: Store, alloc: Allocator) !?[]u8 {
        var directory = (try self.openRememberedDirectory(false)) orelse return null;
        defer directory.close();
        const name = self.rememberedSessionFilename();
        const path_stat = directory.dir.statFile(io_mod.getIo(), &name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (path_stat.kind != .file) return error.InvalidRememberedSession;
        var file = io_mod.openFileNoFollow(directory.dir, &name, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(io_mod.getIo());
        return try readRememberedSessionFile(alloc, &file);
    }

    fn readRememberedSessionFile(alloc: Allocator, file: *std.Io.File) ![]u8 {
        const stat = try file.stat(io_mod.getIo());
        // An atomic replacement can unlink the valid version already opened here.
        if (stat.kind != .file or stat.nlink > 1 or (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600) or stat.size > 256) {
            return error.InvalidRememberedSession;
        }
        const bytes = try io_mod.readFileToEnd(alloc, file, 256);
        defer mem_utils.free(alloc, bytes);
        return try mem_utils.dupe(alloc, try parseRememberedSessionId(bytes));
    }

    /// Publishes one interactive selection. Conversation writes retain their own lock.
    pub fn rememberSessionId(self: Store, alloc: Allocator, session_id: []const u8) !void {
        if (self.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        try validateSessionId(session_id);
        var directory = (try self.openRememberedDirectory(true)) orelse return error.SessionStoreUnavailable;
        defer directory.close();
        const name = self.rememberedSessionFilename();
        var buffer: [256]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buffer, "{s}\n", .{session_id});
        try io_mod.durableReplaceVerified(alloc, &directory, &name, bytes);
    }

    /// Called after Dream saved its private run snapshot, with the session's
    /// write mutex held and no Dream mutex held. The sidecar itself is the
    /// durable retention evidence; no synthetic turn or usage is recorded.
    /// A remembered-selection failure leaves the saved session retained and
    /// may be retried against this same writer and Dream root.
    pub fn retainDreamSession(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
        dream_root: []const u8,
    ) !void {
        if (self.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        try loaded.requireWritable();
        const session_path = std.fs.path.dirname(dream_root) orelse return error.DreamSessionMismatch;
        const sessions_path = std.fs.path.dirname(session_path) orelse return error.DreamSessionMismatch;
        if (!std.mem.eql(u8, std.fs.path.basename(dream_root), "dream") or
            !std.mem.eql(u8, sessions_path, self.sessions_dir) or
            !std.mem.eql(u8, std.fs.path.basename(session_path), loaded.active_id) or
            !std.mem.eql(u8, loaded.active_id, loaded.state.id) or
            !std.mem.eql(u8, loaded.active_id, loaded.log.session_id))
        {
            return error.DreamSessionMismatch;
        }
        const writer_path = try io_mod.dirRealpathAlloc(alloc, loaded.log.dir.dir, "");
        defer mem_utils.free(alloc, writer_path);
        if (!std.mem.eql(u8, writer_path, session_path)) return error.DreamSessionMismatch;
        if (!try hasDurableDreamSidecar(loaded.log.dir.dir)) return error.DreamSessionSidecarMissing;
        try self.rememberSessionId(alloc, loaded.active_id);
    }

    /// Called after a comic run saved record.json or a page, with the session's
    /// write mutex held. Artifacts retain the session independently of whether
    /// remembered-selection publication succeeds; no synthetic turn is added.
    pub fn retainComicSession(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
        comic_run_dir: []const u8,
    ) !void {
        if (self.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        try loaded.requireWritable();
        const run_id = std.fs.path.basename(comic_run_dir);
        validateSessionId(run_id) catch return error.ComicSessionMismatch;
        const comic_path = std.fs.path.dirname(comic_run_dir) orelse return error.ComicSessionMismatch;
        const session_path = std.fs.path.dirname(comic_path) orelse return error.ComicSessionMismatch;
        const sessions_path = std.fs.path.dirname(session_path) orelse return error.ComicSessionMismatch;
        if (!std.mem.eql(u8, std.fs.path.basename(comic_path), "comic") or
            !std.mem.eql(u8, sessions_path, self.sessions_dir) or
            !std.mem.eql(u8, std.fs.path.basename(session_path), loaded.active_id) or
            !std.mem.eql(u8, loaded.active_id, loaded.state.id) or
            !std.mem.eql(u8, loaded.active_id, loaded.log.session_id))
        {
            return error.ComicSessionMismatch;
        }
        const writer_path = try io_mod.dirRealpathAlloc(alloc, loaded.log.dir.dir, "");
        defer mem_utils.free(alloc, writer_path);
        if (!std.mem.eql(u8, writer_path, session_path)) return error.ComicSessionMismatch;
        if (!try hasDurableComicArtifacts(loaded.log.dir.dir, run_id)) return error.ComicSessionSidecarMissing;
        try self.rememberSessionId(alloc, loaded.active_id);
    }

    fn rememberedSessionFilename(self: Store) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(normalizeWorkspaceRoot(self.workspace_root), &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    fn openRememberedDirectory(self: Store, create: bool) !?io_mod.VerifiedDir {
        const zio = io_mod.getIo();
        var home = std.Io.Dir.openDirAbsolute(zio, self.home_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer home.close(zio);
        var profile = home.openDir(zio, profile_paths.root_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer profile.close(zio);
        if ((@import("builtin").os.tag != .windows and (try profile.stat(zio)).permissions.toMode() & 0o777 != 0o700)) return error.SessionPathUnsafe;
        if (create) return try io_mod.openOrCreateVerifiedPrivateDirFromDir(profile, "continue");
        var directory = profile.openDir(zio, "continue", .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer directory.close(zio);
        if ((@import("builtin").os.tag != .windows and (try directory.stat(zio)).permissions.toMode() & 0o777 != 0o700)) return error.SessionPathUnsafe;
        return .{ .dir = directory };
    }

    /// Starts a brand-new writable session from `state`, with default log options.
    pub fn startWritableSession(
        self: Store,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
    ) !LoadedWritableSession {
        return self.startWritableSessionWithOptions(alloc, state, .{});
    }

    /// Starts a new conversation and attaches its writable managed-child
    /// capability. Caller owns the returned session.
    pub fn startWritableSessionWithOptions(
        self: Store,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        options: session_log.Options,
    ) !LoadedWritableSession {
        var root = self.canonical_root;
        var loaded = try root.startConversationSession(
            alloc,
            state,
            options,
        );
        errdefer loaded.deinit(alloc);
        try self.attachWritableChildCapability(alloc, &loaded);
        return loaded;
    }

    fn startRecoveryStagedSession(
        self: Store,
        alloc: Allocator,
        staging_root: *session_log.Root,
        state: session_codec.DurableSessionState,
        options: session_log.Options,
    ) !LoadedWritableSession {
        var loaded = try staging_root.startConversationSession(alloc, state, options);
        errdefer loaded.deinit(alloc);
        try self.attachWritableChildCapability(alloc, &loaded);
        return loaded;
    }

    fn initRecoveryStagingRoot(
        self: Store,
        alloc: Allocator,
    ) !session_log.Root {
        var root = self.canonical_root;
        const sessions = &(root.sessions orelse
            return error.SessionStoreUnavailable);
        var staging = try io_mod.openOrCreateVerifiedPrivateDir(
            sessions,
            recovery_staging_dir,
        );
        errdefer staging.close();
        return .{
            .sessions = staging,
            .display_root = try std.fs.path.join(
                alloc,
                &.{ self.sessions_dir, recovery_staging_dir },
            ),
            .mode = .writable,
        };
    }

    fn deinitRecoveryStagingRoot(
        self: Store,
        alloc: Allocator,
        staging_root: *session_log.Root,
    ) void {
        staging_root.deinit(alloc);
        const sessions = &(self.canonical_root.sessions orelse return);
        sessions.dir.deleteDir(
            io_mod.getIo(),
            recovery_staging_dir,
        ) catch return;
        io_mod.syncVerifiedDir(sessions.dir) catch |err| {
            telemetry.event(.warn, "session", "recovery_staging_cleanup", .{}, "disposition=indeterminate err={s}", .{@errorName(err)});
        };
    }

    fn acquireRecoveryStagingLock(
        self: Store,
        deadline_ms: u64,
    ) !io_mod.TimedAdvisoryLock {
        var root = self.canonical_root;
        const sessions = &(root.sessions orelse
            return error.SessionStoreUnavailable);
        return io_mod.acquireTimedAdvisoryLock(
            sessions,
            recovery_staging_lock_file,
            deadline_ms,
        ) catch |err| switch (err) {
            error.LockBusy => error.SessionBusy,
            error.LockUnsupported => error.SessionLockUnsupported,
            else => return err,
        };
    }

    fn cleanupAbandonedRecoveryStages(
        staging_root: *session_log.Root,
    ) !void {
        const staging = &(staging_root.sessions orelse
            return error.SessionStoreUnavailable);
        var entries = staging.dir.iterate();
        var changed = false;
        while (try entries.next(io_mod.getIo())) |entry| {
            if (entry.kind != .directory) continue;
            validateSessionId(entry.name) catch continue;
            try staging.dir.deleteTree(io_mod.getIo(), entry.name);
            changed = true;
            telemetry.event(.info, "session", "recovery_staging_abandoned_target_removed", .{}, "", .{});
        }
        if (changed) try io_mod.syncVerifiedDir(staging.dir);
    }

    fn promoteRecoveryStagedSession(
        self: Store,
        staging_root: *session_log.Root,
        session_id: []const u8,
    ) !RecoveryPromotionStatus {
        const staging = &(staging_root.sessions orelse
            return error.SessionStoreUnavailable);
        const sessions = &(self.canonical_root.sessions orelse
            return error.SessionStoreUnavailable);
        try staging.dir.rename(
            session_id,
            sessions.dir,
            session_id,
            io_mod.getIo(),
        );
        io_mod.syncVerifiedDir(sessions.dir) catch |err| {
            telemetry.log(.err, "session", .{}, "recovery promotion session root sync failed err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        io_mod.syncVerifiedDir(staging.dir) catch |err| {
            telemetry.log(.err, "session", .{}, "recovery promotion staging root sync failed err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        return .promoted;
    }

    /// Consumes `loaded` on every return.
    fn discardRecoveryStagedSession(
        staging_root: *session_log.Root,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
    ) PristineDiscardDisposition {
        defer loaded.deinit(alloc);
        if (staging_root.mode != .writable) {
            telemetry.event(.err, "session", "recovery_staging_discard", .{}, "disposition=retained reason=guard_failed", .{});
            return .retained;
        }
        const writer_belongs_to_store = loadedWriterBelongsToRoot(
            alloc,
            loaded,
            staging_root.display_root,
        ) catch |err| {
            telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=retained reason=store_root_unverified err={s}", .{@errorName(err)});
            return .retained;
        };
        if (!writer_belongs_to_store) {
            telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=retained reason=store_root_mismatch", .{});
            return .retained;
        }
        const sessions = &(staging_root.sessions orelse {
            telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=indeterminate stage=sessions_root", .{});
            return .indeterminate;
        });
        sessions.dir.deleteTree(io_mod.getIo(), loaded.active_id) catch |err| {
            telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=indeterminate stage=delete err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        io_mod.syncVerifiedDir(sessions.dir) catch |err| {
            telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=indeterminate stage=sync err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        telemetry.event(.warn, "session", "recovery_staging_discard", .{}, "disposition=discarded", .{});
        return .discarded;
    }

    /// Consumes `loaded` on every return. A confirmed result means the canonical
    /// session directory was removed and the sessions parent was synced.
    pub fn discardPristineStartedSession(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
    ) PristineDiscardDisposition {
        if (!isPristineStartedSession(loaded)) {
            loaded.deinit(alloc);
            telemetry.event(.err, "session", "pristine_session_discard", .{}, "disposition=retained reason=guard_failed", .{});
            return .retained;
        }
        return self.deleteWriterOwnedSession(
            alloc,
            loaded,
            "pristine_session_discard",
            true,
        );
    }

    /// Consumes an exact writable session on every return. Policy checks such
    /// as terminal one-off admission remain with the caller that owns them.
    pub fn deleteCommittedSession(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
    ) PristineDiscardDisposition {
        return self.deleteWriterOwnedSession(
            alloc,
            loaded,
            "committed_session_delete",
            true,
        );
    }

    fn deleteWriterOwnedSession(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
        event_name: []const u8,
        cascade_children: bool,
    ) PristineDiscardDisposition {
        defer loaded.deinit(alloc);
        if (self.canonical_root.mode != .writable or
            !std.mem.eql(u8, self.workspace_root, loaded.state.workspace_root))
        {
            telemetry.event(.err, "session", event_name, .{}, "disposition=retained reason=guard_failed", .{});
            return .retained;
        }
        const writer_belongs_to_store = loadedWriterBelongsToStore(
            self,
            alloc,
            loaded,
        ) catch |err| {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=retained reason=store_root_unverified err={s}", .{@errorName(err)});
            return .retained;
        };
        if (!writer_belongs_to_store) {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=retained reason=store_root_mismatch", .{});
            return .retained;
        }
        const sessions = &(self.canonical_root.sessions orelse {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=sessions_root", .{});
            return .indeterminate;
        });
        if (cascade_children and !self.deleteOwnedSubagentChildren(
            alloc,
            loaded.active_id,
            event_name,
        )) {
            return .indeterminate;
        }
        sessions.dir.deleteTree(io_mod.getIo(), loaded.active_id) catch |err| {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=delete err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        io_mod.syncVerifiedDir(sessions.dir) catch |err| {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=sync err={s}", .{@errorName(err)});
            return .indeterminate;
        };
        telemetry.event(.warn, "session", event_name, .{}, "disposition=discarded", .{});
        return .discarded;
    }

    fn deleteOwnedSubagentChildren(
        self: Store,
        alloc: Allocator,
        parent_id: []const u8,
        event_name: []const u8,
    ) bool {
        const children = self.loadOwnedSubagentChildIds(alloc, parent_id) catch |err| {
            telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=child_index err={s}", .{@errorName(err)});
            return false;
        };
        defer {
            for (children) |child_id| mem_utils.free(alloc, child_id);
            if (children.len > 0) mem_utils.free(alloc, children);
        }
        for (children) |child_id| {
            if (!(self.childOwnerMatches(alloc, child_id, parent_id) catch |err| {
                telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=child_owner child_id={s} err={s}", .{ child_id, @errorName(err) });
                return false;
            })) {
                telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=child_owner child_id={s} err=OwnerMismatch", .{child_id});
                return false;
            }
            var child = self.resumeForWrite(alloc, child_id) catch |err| switch (err) {
                error.SessionNotFound => continue,
                else => {
                    telemetry.event(.warn, "session", event_name, .{}, "disposition=indeterminate stage=child_resume child_id={s} err={s}", .{ child_id, @errorName(err) });
                    return false;
                },
            };
            if (self.deleteWriterOwnedSession(
                alloc,
                &child,
                event_name,
                false,
            ) != .discarded) {
                return false;
            }
        }
        return true;
    }

    /// Reads the bounded parent-owned registry without creating state.
    /// The caller owns the returned slice and each child ID.
    pub fn loadOwnedSubagentChildIds(
        self: Store,
        alloc: Allocator,
        parent_id: []const u8,
    ) ![][]u8 {
        var capability = try self.openSubagentControlCapabilityReadOnly(
            alloc,
            parent_id,
            .{},
        );
        defer capability.deinit();
        var file = capability.openFileReadOnly(
            alloc,
            .subagent_control,
            "children.json",
        ) catch |err| switch (err) {
            error.FileNotFound => return alloc.alloc([]u8, 0),
            else => return err,
        };
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, 512 * 1024);
        defer mem_utils.free(alloc, bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSubagentState;
        const stored_parent = parsed.value.object.get("parent_id") orelse
            return error.InvalidSubagentState;
        const children_value = parsed.value.object.get("children") orelse
            return error.InvalidSubagentState;
        if (stored_parent != .string or
            !std.mem.eql(u8, stored_parent.string, parent_id) or
            children_value != .array or children_value.array.items.len > 256)
        {
            return error.InvalidSubagentState;
        }
        const result = try alloc.alloc([]u8, children_value.array.items.len);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |child_id| mem_utils.free(alloc, child_id);
            mem_utils.free(alloc, result);
        }
        for (children_value.array.items) |item| {
            if (item != .object) return error.InvalidSubagentState;
            const id = item.object.get("id") orelse return error.InvalidSubagentState;
            if (id != .string) return error.InvalidSubagentState;
            session_layout.validateSessionId(id.string) catch
                return error.InvalidSubagentState;
            result[initialized] = try mem_utils.dupe(alloc, id.string);
            initialized += 1;
        }
        return result;
    }

    fn childOwnerMatches(
        self: Store,
        alloc: Allocator,
        child_id: []const u8,
        parent_id: []const u8,
    ) !bool {
        var capability = self.openSubagentControlCapabilityReadOnly(
            alloc,
            child_id,
            .{},
        ) catch |err| switch (err) {
            error.SessionNotFound => return true,
            else => return err,
        };
        defer capability.deinit();
        var file = try capability.openFileReadOnly(
            alloc,
            .subagent_control,
            "owner.json",
        );
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, 4096);
        defer mem_utils.free(alloc, bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const stored_parent = parsed.value.object.get("parent_id") orelse return false;
        return stored_parent == .string and
            std.mem.eql(u8, stored_parent.string, parent_id);
    }

    /// Read-only graph snapshot. Linear conversation logs have deterministic
    /// event IDs immediately; no write is needed to show the picker.
    pub fn treeSnapshot(self: Store, alloc: Allocator, session_id: []const u8) !session_tree.Snapshot {
        try validateSessionId(session_id);
        var dir = try self.openSessionDir(session_id);
        defer dir.close();
        var tree = try session_tree.Tree.load(alloc, &dir);
        defer tree.deinit();
        return tree.snapshot(alloc);
    }

    /// The caller owns the active writer and must settle its worker first.
    /// On success writer.state is hydrated selected context, suitable for the
    /// normal runtime installation path. Archive readers see the same branch.
    pub fn navigateTree(self: Store, alloc: Allocator, writer: *LoadedWritableSession, target: session_tree.NodeId) !session_tree.Navigation {
        if (!try loadedWriterBelongsToStore(self, alloc, writer)) return error.SessionPathUnsafe;
        var prepared = try writer.prepareTreeNavigation(alloc, target);
        defer prepared.deinit(alloc);
        if (comptime builtin.is_test) try self.test_hooks.observe(.navigation_prepared);
        try resolveSessionSnapshotLocators(alloc, prepared.state.?.history, null, self.sessions_dir, writer.active_id);
        if (prepared.navigation.?.editor_user) |*user| {
            if (comptime builtin.is_test) try self.test_hooks.observe(.navigation_editor_resolving);
            const path = try std.fs.path.join(alloc, &.{ self.sessions_dir, writer.active_id, "images" });
            defer mem_utils.free(alloc, path);
            try resolveImageSnapshotLocators(alloc, user.images, path);
        }
        return writer.commitTreeNavigation(alloc, &prepared);
    }

    /// Forks only the selected ancestry into a separately owned session. Null
    /// target copies the current leaf; a user target returns that user's draft.
    /// Mutable child registries, terminal proofs, recovery, and approvals are
    /// not cloned. Historical artifacts are copied before publication.
    pub fn forkSession(self: Store, alloc: Allocator, source: *LoadedWritableSession, target: ?session_tree.NodeId) !ForkResult {
        if (!try loadedWriterBelongsToStore(self, alloc, source)) return error.SessionPathUnsafe;
        try source.requireTreeBoundary();
        var tree = try session_tree.Tree.load(alloc, &source.log.dir);
        defer tree.deinit();
        var user_meta = try session_user_meta.Index.load(alloc, &source.log.dir);
        defer user_meta.deinit();
        tree.user_meta = &user_meta;
        var navigation = if (target) |id| try tree.select(alloc, id) else session_tree.Navigation{ .selected = tree.doc.selected };
        errdefer navigation.deinit(alloc);
        tree.doc.close_tail = true;
        try tree.retain_selected_path();
        navigation.selected = tree.doc.selected;
        // Workspace snapshot ownership belongs to the checkpoint provider. A
        // conversation fork cannot claim that source-owned checkpoints moved.
        // Preserve the opaque references for the host to explicitly rebind.
        var initial = try source.state.dupe(alloc);
        defer initial.deinit(alloc);
        const fork_id = try generateSessionId(alloc);
        mem_utils.free(alloc, initial.id);
        initial.id = fork_id;
        session.freeHistoryTurnSlice(alloc, initial.history);
        initial.history = &.{};
        initial.context_history_start = 0;
        if (initial.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        initial.recovery_checkpoint = null;
        initial.permission_state.deinit(alloc);
        initial.permission_state = .{};
        if (initial.last_subagent_work_id) |id| mem_utils.free(alloc, id);
        initial.last_subagent_work_id = null;
        initial.subagent_child = false;
        if (initial.usage) |*usage| usage.deinit(alloc);
        initial.usage = null;
        initial.total_input_tokens = 0;
        initial.total_output_tokens = 0;
        initial.created_at_ms = io_mod.milliTimestamp();
        initial.updated_at_ms = initial.created_at_ms;
        var staging_lock = try self.acquireRecoveryStagingLock(2000);
        defer staging_lock.release();
        var staging_root = try self.initRecoveryStagingRoot(alloc);
        defer self.deinitRecoveryStagingRoot(alloc, &staging_root);
        var forked = try self.startRecoveryStagedSession(alloc, &staging_root, initial, .{});
        var fork_owned = true;
        errdefer if (fork_owned) {
            _ = discardRecoveryStagedSession(&staging_root, alloc, &forked);
        };
        try session_tree.copy_artifacts(alloc, &source.log.dir, &forked.log.dir);
        try session_user_meta.copyUsers(alloc, &source.log.dir, &forked.log.dir);
        try tree.publish(alloc, &forked.log.dir);
        // Validate every referenced result/replay in the unpublished copy,
        // including synthetic boundary results generated by tree publication.
        const archive = try session_log.loadConversationArchive(alloc, &forked.log.dir);
        defer session.freeHistoryTurnSlice(alloc, archive);
        const target_artifacts = try forked.childCapability();
        _ = try copyRecoveredManagedChildren(alloc, archive, null, target_artifacts, target_artifacts);
        if (try source.conversationTitle(alloc)) |title| {
            defer mem_utils.free(alloc, title);
            _ = try forked.renameConversation(alloc, title);
        }
        const promotion = try self.promoteRecoveryStagedSession(&staging_root, initial.id);
        forked.deinit(alloc);
        fork_owned = false;
        if (promotion == .indeterminate) return error.SessionPersistenceUncertain;
        var result = try self.resumeForWrite(alloc, initial.id);
        errdefer result.deinit(alloc);
        if (navigation.editor_user) |*user| {
            const path = try std.fs.path.join(alloc, &.{ self.sessions_dir, initial.id, "images" });
            defer mem_utils.free(alloc, path);
            try resolveImageSnapshotLocators(alloc, user.images, path);
        }
        return .{ .writable = result, .navigation = navigation };
    }

    /// Captures only the settled child's selected model-history projection.
    /// Returned state is owned; target must remain unpublished on failure.
    pub fn exportOwnedChildContext(self: Store, alloc: Allocator, parent_id: []const u8, child_id: []const u8, target: *io_mod.VerifiedDir) !session_codec.DurableSessionState {
        if (self.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        var ownership = try self.openSubagentControlCapabilityReadOnly(alloc, child_id, .{});
        defer ownership.deinit();
        try requireOwnedChildMarker(alloc, &ownership, parent_id);
        var root = self.canonical_root;
        var source = try root.resumeForWrite(alloc, child_id, .{});
        defer source.deinit(alloc);
        try self.attachWritableChildCapability(alloc, &source);
        try requireOwnedChildWriter(alloc, &source, parent_id);
        source.releaseHydrationHistory(alloc);
        var metadata = source.state;
        metadata.permission_state = .{};
        metadata.last_subagent_work_id = null;
        metadata.usage = null;
        metadata.recovery_checkpoint = null;
        metadata.total_input_tokens = 0;
        metadata.total_output_tokens = 0;
        var state = try metadata.dupe(alloc);
        errdefer state.deinit(alloc);
        // Reload the native selected archive: ordinary resume is deliberately
        // tolerant of missing snapcompact pages and may have dropped their
        // locators from hydration. Resource export must validate original refs.
        const archive = try session_log.loadConversationArchive(alloc, &source.log.dir);
        state.history = archive;
        state.context_history_start = latestCheckpointHistoryIndex(archive);
        sanitizeOwnedContext(alloc, &state);
        try copyOwnedContextArtifacts(alloc, &state, &source.log.dir, target);
        return state;
    }

    /// Publishes a detached hidden child only after its owned artifacts and
    /// immutable owner marker are durable in recovery staging.
    pub fn materializeOwnedChildContext(self: Store, alloc: Allocator, parent_id: []const u8, context: session_codec.DurableSessionState, artifacts: *io_mod.VerifiedDir) ![]u8 {
        if (self.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        try validateSessionId(parent_id);
        var state = try context.dupe(alloc);
        defer state.deinit(alloc);
        sanitizeOwnedContext(alloc, &state);
        const fresh_id = try generateSessionId(alloc);
        mem_utils.free(alloc, state.id);
        state.id = fresh_id;
        const workspace = try mem_utils.dupe(alloc, self.workspace_root);
        mem_utils.free(alloc, state.workspace_root);
        state.workspace_root = workspace;
        state.created_at_ms = io_mod.milliTimestamp();
        state.updated_at_ms = state.created_at_ms;
        const result = try mem_utils.dupe(alloc, state.id);
        errdefer mem_utils.free(alloc, result);
        var staging_lock = try self.acquireRecoveryStagingLock(2000);
        defer staging_lock.release();
        var root = try self.initRecoveryStagingRoot(alloc);
        defer self.deinitRecoveryStagingRoot(alloc, &root);
        try cleanupAbandonedRecoveryStages(&root);
        var child = try self.startRecoveryStagedSession(alloc, &root, state, .{});
        var owned = true;
        defer if (owned) {
            _ = discardRecoveryStagedSession(&root, alloc, &child);
        };
        try copyOwnedContextArtifacts(alloc, &state, artifacts, &child.log.dir);
        const marker = try std.json.Stringify.valueAlloc(alloc, .{ .schema_version = @as(u8, 1), .parent_id = parent_id }, .{});
        defer mem_utils.free(alloc, marker);
        var owner = try (try child.childCapability()).createExclusiveFile(alloc, .subagent_control, "owner.json");
        defer owner.deinit();
        try owner.writeAll(marker);
        try owner.sync();
        const promoted = try self.promoteRecoveryStagedSession(&root, state.id);
        child.deinit(alloc);
        owned = false;
        if (promoted == .indeterminate) return error.SessionPersistenceUncertain;
        return result;
    }

    /// Resumes a specific session by id for writing, rebinding it to this store's
    /// workspace if needed.
    pub fn resumeForWrite(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !LoadedWritableSession {
        return self.resumeTargetForWrite(
            alloc,
            .{ .id = session_id },
            self.workspace_root,
            .{},
        );
    }

    /// Resolves the workspace-local `last` attach selector with writable `.last`
    /// ranking, but only among sessions a listing would offer as resumable, so
    /// a live session nobody has prompted yet is never selected. Caller owns
    /// the id. This does not acquire another session writer.
    pub fn selectLastSessionId(self: Store, alloc: Allocator) ![]u8 {
        return try self.selectWritableLastId(alloc, self.workspace_root, true) orelse error.NoSavedSessions;
    }

    /// Resumes a target (a specific id, or the latest) for writing under
    /// `workspace_root`, recovering interrupted
    /// authority transitions as needed. Caller owns the returned session.
    pub fn resumeTargetForWrite(
        self: Store,
        alloc: Allocator,
        target: ResumeTarget,
        workspace_root: []const u8,
        options: ResumeOptions,
    ) !LoadedWritableSession {
        try validateWorkspaceRoot(workspace_root);
        var loaded = switch (target) {
            .id => |session_id| try self.resumeExactForWrite(
                alloc,
                session_id,
                workspace_root,
                true,
                options,
            ),
            .last => try self.resumeLatestByDiscovery(alloc, workspace_root, options),
        };
        errdefer loaded.deinit(alloc);
        try self.attachWritableChildCapability(alloc, &loaded);
        return loaded;
    }

    fn resumeLatestByDiscovery(
        self: Store,
        alloc: Allocator,
        workspace_root: []const u8,
        options: ResumeOptions,
    ) !LoadedWritableSession {
        for (0..2) |attempt| {
            const loaded = self.resumeLatestDiscoveryAttempt(
                alloc,
                workspace_root,
                options,
            ) catch |err| {
                if (attempt == 0 and
                    (err == error.SessionNotFound or err == error.FileNotFound))
                {
                    continue;
                }
                return err;
            };
            return loaded;
        }
        unreachable;
    }

    fn resumeLatestDiscoveryAttempt(
        self: Store,
        alloc: Allocator,
        workspace_root: []const u8,
        options: ResumeOptions,
    ) !LoadedWritableSession {
        try options.log.test_controls.boundary(.latest_barrier_completed);
        const selected = try self.selectWritableLastId(
            alloc,
            workspace_root,
            false,
        ) orelse return session_log.failLoadedWritableSession(error.NoSavedSessions);
        defer mem_utils.free(alloc, selected);
        var loaded = self.resumeExactForWrite(
            alloc,
            selected,
            workspace_root,
            false,
            options,
        ) catch |err| {
            logDiscoveryError(.workspace_writable_last, selected, err);
            return err;
        };
        errdefer loaded.deinit(alloc);
        return loaded;
    }

    /// Loads a session's full durable state read-only. Caller owns the state.
    pub fn loadReadOnly(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !session_codec.DurableSessionState {
        var detail = try self.loadReadOnlyDetail(alloc, session_id, .{});
        detail.summary.deinit(alloc);
        const state = detail.state;
        detail.state = undefined;
        return state;
    }

    /// Replays complete canonical conversation turns without retaining the archive.
    /// The visitor borrows each turn only for the duration of append().
    pub fn visitConversationHistory(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        visitor: anytype,
    ) !void {
        try validateSessionId(session_id);
        var dir = try self.openSessionDir(session_id);
        defer dir.close();
        var buffer: [8192]u8 = undefined;
        var reader = try session_log.ConversationHistoryReader.init(alloc, &dir, &buffer);
        defer reader.deinit();
        // Projection renders each checkpoint where it was recorded; visitors
        // that only want conversation turns skip compacted_summary.
        reader.yield_checkpoints = true;
        while (try reader.next()) |turn| {
            var turns = [_]session.HistoryTurn{turn};
            defer session.freeHistoryTurn(alloc, turns[0]);
            try resolveSessionSnapshotLocators(alloc, &turns, null, self.sessions_dir, session_id);
            try visitor.append(turns[0]);
        }
    }

    /// Reads only the immutable initial-event child identity for a materialized
    /// conversation session.
    pub fn loadSubagentChildIdentity(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !bool {
        return self.canonical_root.loadSubagentChildIdentity(alloc, session_id);
    }

    /// Reads one bounded chronological history page without acquiring the
    /// session writer lock. The cursor is opaque and anchored to the history
    /// length that produced it, so later appends cannot duplicate older pages.
    pub fn loadHistoryPage(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        cursor: ?[]const u8,
        limit: usize,
    ) LoadHistoryPageError!store_types.HistoryPage {
        validateSessionId(session_id) catch return error.InvalidSessionId;
        if (limit == 0 or limit > 100) return error.InvalidHistoryPageLimit;
        if (cursor) |raw| _ = try parseConversationHistoryPageCursor(raw);
        var session_dir = self.openSessionDir(session_id) catch |err|
            return mapHistoryPageLoadError(err);
        defer session_dir.close();
        if (session_log.readConversationMetadata(alloc, &session_dir) catch |err|
            return mapHistoryPageLoadError(err)) |metadata|
        {
            defer metadata.deinit();
            if (!std.mem.eql(u8, metadata.value.id, session_id)) return error.CorruptSession;
            _ = session.ConversationLanguage.fromSlice(metadata.value.conversation_language) catch return error.CorruptSession;
            const tree_revision = (session_tree.revision(&session_dir) catch |err| return mapHistoryPageLoadError(err)) orelse 0;
            if (comptime builtin.is_test) self.test_hooks.observe(.history_revision_sampled) catch |err| return mapHistoryPageLoadError(err);
            const cache = self.canonical_root.history_cache orelse return error.SessionStoreUnavailable;
            var history = cache.open(alloc, &session_dir, session_id) catch |err| return mapHistoryPageLoadError(err);
            defer history.deinit();
            if (history.tree_revision != tree_revision) return error.StaleHistoryPageCursor;
            if (comptime builtin.is_test) self.test_hooks.observe(.history_classified) catch |err| return mapHistoryPageLoadError(err);
            if (((session_tree.revision(&session_dir) catch |err| return mapHistoryPageLoadError(err)) orelse 0) != tree_revision) return error.StaleHistoryPageCursor;
            const snapshot = if (cursor) |raw|
                try parseConversationHistoryPageCursor(raw)
            else
                ConversationHistoryPageCursor{
                    .session_id = metadata.value.id,
                    .history_len = history.history_len,
                    .start = history.history_len,
                    .tree_revision = tree_revision,
                };
            if (snapshot.tree_revision != tree_revision) return error.StaleHistoryPageCursor;
            if (!std.mem.eql(u8, snapshot.session_id, session_id)) {
                return error.InvalidHistoryPageCursor;
            }
            if (snapshot.history_len > history.history_len) {
                return error.StaleHistoryPageCursor;
            }
            const window = selectHistoryPageWindow(
                snapshot.history_len,
                snapshot.start,
                limit,
            );
            const turns = history.loadRange(alloc, window.start, window.end) catch |err| return mapHistoryPageLoadError(err);
            errdefer session.freeHistoryTurnSlice(alloc, turns);
            if (((session_tree.revision(&session_dir) catch |err| return mapHistoryPageLoadError(err)) orelse 0) != tree_revision) return error.StaleHistoryPageCursor;
            resolveSessionSnapshotLocators(
                alloc,
                turns,
                null,
                self.sessions_dir,
                session_id,
            ) catch |err| return mapHistoryPageLoadError(err);
            const next_cursor = if (window.start > 0) blk: {
                var encoded: [512]u8 = undefined;
                const raw = formatConversationHistoryPageCursor(&encoded, .{
                    .session_id = session_id,
                    .history_len = snapshot.history_len,
                    .start = window.start,
                    .tree_revision = tree_revision,
                }) catch return error.SessionStoreUnavailable;
                break :blk try mem_utils.dupe(alloc, raw);
            } else null;
            errdefer if (next_cursor) |value| mem_utils.free(alloc, value);
            return .{
                .session_id = try mem_utils.dupe(alloc, session_id),
                .revision_ms = if (history.history_len == 0 and !history.has_checkpoint)
                    metadata.value.updated_at_ms
                else
                    @max(metadata.value.updated_at_ms, history.modified_at_ms),
                .history_len = snapshot.history_len,
                .turns = turns,
                .next_cursor = next_cursor,
            };
        }
        return error.UnsupportedSessionFormat;
    }

    /// Opens read-only managed-child storage for a session, validating it loads.
    pub fn openChildCapabilityReadOnly(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !session_child_store.SessionChildCapability {
        var detail = try self.loadReadOnlyDetail(alloc, session_id, .{});
        detail.deinit(alloc);

        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        const display_path = try sessionDirPath(
            alloc,
            self.sessions_dir,
            session_id,
        );
        defer mem_utils.free(alloc, display_path);
        return session_child_store.SessionChildCapability.init(
            alloc,
            session_dir.dir,
            display_path,
            .read_only,
        );
    }

    /// Opens child storage for a session id that was already accepted by list
    /// or another caller-owned read-only selection. This avoids replaying the
    /// canonical event log when only managed child routes are needed.
    pub fn openListedChildCapabilityReadOnly(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !session_child_store.SessionChildCapability {
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        const display_path = try sessionDirPath(
            alloc,
            self.sessions_dir,
            session_id,
        );
        defer mem_utils.free(alloc, display_path);
        return session_child_store.SessionChildCapability.init(
            alloc,
            session_dir.dir,
            display_path,
            .read_only,
        );
    }

    /// Opens verified read-only storage restricted to subagent control files.
    /// The caller has already classified the session; no history is replayed.
    pub fn openListedSubagentControlReadOnly(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !?session_child_store.SessionChildCapability {
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        if (!try authority_module.entryExistsRelative(&session_dir, "subagent")) return null;
        const display = try sessionDirPath(alloc, self.sessions_dir, session_id);
        defer mem_utils.free(alloc, display);
        return try session_child_store.SessionChildCapability.initSubagentControl(alloc, session_dir.dir, display, .read_only, .{});
    }

    /// Opens verified read-only storage restricted to subagent control files.
    pub fn openSubagentControlCapabilityReadOnly(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: session_child_store.Options,
    ) OpenSubagentControlError!session_child_store.SessionChildCapability {
        return self.openSubagentControlCapabilityMode(
            alloc,
            session_id,
            .read_only,
            options,
        );
    }

    /// Opens verified writable storage restricted to subagent control files.
    /// The returned capability never owns `session.lock` and cannot mutate the
    /// transcript or any other managed-child route.
    pub fn openSubagentControlCapabilityWritable(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: session_child_store.Options,
    ) OpenSubagentControlError!session_child_store.SessionChildCapability {
        if (self.canonical_root.mode != .writable) return error.SessionStoreUnavailable;
        return self.openSubagentControlCapabilityMode(
            alloc,
            session_id,
            .writable,
            options,
        );
    }

    fn openSubagentControlCapabilityMode(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        mode: session_child_store.Mode,
        options: session_child_store.Options,
    ) OpenSubagentControlError!session_child_store.SessionChildCapability {
        validateSessionId(session_id) catch return error.InvalidSessionId;

        var session_dir = self.openSessionDir(session_id) catch |err| return switch (err) {
            error.InvalidSessionId => error.InvalidSessionId,
            error.SessionNotFound => error.SessionNotFound,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            else => error.SessionStoreUnavailable,
        };
        defer session_dir.close();
        validateSubagentControlSession(alloc, &session_dir, session_id) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            else => error.SessionStoreUnavailable,
        };
        const display_path = sessionDirPath(
            alloc,
            self.sessions_dir,
            session_id,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidSessionId => error.InvalidSessionId,
        };
        defer mem_utils.free(alloc, display_path);
        return session_child_store.SessionChildCapability.initSubagentControl(
            alloc,
            session_dir.dir,
            display_path,
            mode,
            options,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SessionPathUnsafe => error.SessionPathUnsafe,
            error.PrivateStatePermissionsUnsupported => error.PrivateStatePermissionsUnsupported,
            error.SessionChildStoreFailed => error.SessionChildStoreFailed,
        };
    }

    fn validateSubagentControlSession(
        alloc: Allocator,
        session_dir: *io_mod.VerifiedDir,
        session_id: []const u8,
    ) !void {
        var metadata = (try session_log.readConversationMetadata(alloc, session_dir)) orelse
            return error.UnsupportedSessionSchema;
        defer metadata.deinit();
        if (!std.mem.eql(u8, metadata.value.id, session_id)) return error.InvalidSessionFormat;
        _ = try session.ConversationLanguage.fromSlice(metadata.value.conversation_language);
        const event_stat = try session_dir.dir.statFile(io_mod.getIo(), "events.jsonl", .{ .follow_symlinks = false });
        if (event_stat.kind != .file or event_stat.nlink != 1) return error.SessionPathUnsafe;
    }

    fn attachWritableChildCapability(
        self: Store,
        alloc: Allocator,
        loaded: *LoadedWritableSession,
    ) !void {
        const display_path = try sessionDirPath(
            alloc,
            self.sessions_dir,
            loaded.active_id,
        );
        defer mem_utils.free(alloc, display_path);
        const capability = try alloc.create(
            session_child_store.SessionChildCapability,
        );
        errdefer alloc.destroy(capability);
        capability.* = try session_child_store.SessionChildCapability.init(
            alloc,
            loaded.log.dir.dir,
            display_path,
            .writable,
        );
        loaded.child_capability = capability;
    }

    /// Loads a session's summary and state read-only. Caller owns the returned detail.
    pub fn loadReadOnlyDetail(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: ResumeOptions,
    ) !ReadOnlyDetail {
        return self.loadReadOnlyDetailWithHistoryErrors(alloc, session_id, options, false);
    }

    /// Loads detail with a distinct history error for external admission.
    /// Supporting-file failures and ordinary read-only loads retain their errors.
    pub fn loadReadOnlyAdmissionDetail(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: ResumeOptions,
    ) !ReadOnlyDetail {
        return self.loadReadOnlyDetailWithHistoryErrors(alloc, session_id, options, true);
    }

    fn loadReadOnlyDetailWithHistoryErrors(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: ResumeOptions,
        comptime classify_history_errors: bool,
    ) !ReadOnlyDetail {
        try validateSessionId(session_id);
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        if (try session_log.hasConversationMetadata(alloc, &session_dir)) {
            var state = if (classify_history_errors)
                try session_log.loadConversationDetailState(alloc, &session_dir, session_id)
            else blk: {
                var root = self.canonical_root;
                break :blk try root.loadReadOnly(alloc, session_id, options.log);
            };
            errdefer state.deinit(alloc);
            const archive = try session_log.loadConversationArchive(
                alloc,
                &session_dir,
            );
            session.freeHistoryTurnSlice(alloc, state.history);
            state.history = archive;
            state.context_history_start = latestCheckpointHistoryIndex(archive);
            try resolveSessionSnapshotLocators(
                alloc,
                state.history,
                if (state.recovery_checkpoint) |*checkpoint| checkpoint else null,
                self.sessions_dir,
                session_id,
            );
            return .{
                .summary = try summaryFromState(alloc, state),
                .state = state,
            };
        }
        return error.UnsupportedSessionSchema;
    }

    /// Lists all readable sessions newest-first. Caller frees each item and the list.
    pub fn list(self: Store, alloc: Allocator) anyerror!std.ArrayList(SessionSummary) {
        const scan = try self.scanSessionSummariesWithDiagnostics(alloc, .read_only_list, .{});
        return scan.summaries;
    }

    /// Lists externally discoverable sessions, including empty sessions, newest-first.
    /// Caller frees each item and the list.
    pub fn listDiscoverable(self: Store, alloc: Allocator) !std.ArrayList(SessionSummary) {
        const scan = try self.scanSessionSummariesWithDiagnostics(alloc, .read_only_list, .{ .exclude_managed_children = true });
        return scan.summaries;
    }

    pub fn readOnlyCandidates(self: Store) CandidateIterator {
        return .{
            .store = self,
            .entries = if (self.canonical_root.sessions) |dir| dir.dir.iterate() else null,
        };
    }

    /// The caller owns the candidate. No directory handle escapes this read.
    pub fn readOnlyCandidate(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        cancelled: ?*const std.atomic.Value(bool),
    ) !ReadOnlyCandidate {
        if (cancelled) |stop| {
            if (stop.load(.acquire)) return error.Cancelled;
        }
        var dir = try self.openSessionDir(session_id);
        defer dir.close();
        return if (cancelled) |stop|
            discovery.classifyReadOnlyCandidateCancellable(alloc, &dir, session_id, stop)
        else
            classifyReadOnlyCandidate(alloc, &dir, session_id);
    }

    /// Persists the unresolved marker before its matching session checkpoint.
    /// The caller must persist the returned timestamp with that checkpoint.
    pub fn prepareUsageRecoveryCheckpoint(
        self: Store,
        alloc: Allocator,
        writable: *const LoadedWritableSession,
        snapshot: session_usage.Snapshot,
    ) !UsageRecoveryCheckpoint {
        try writable.requireWritable();
        const now_ms = @max(io_mod.milliTimestamp(), 0);
        const timestamp_ms = if (now_ms > writable.state.updated_at_ms)
            now_ms
        else
            std.math.add(
                i64,
                writable.state.updated_at_ms,
                1,
            ) catch return error.InvalidSessionFormat;
        const recovery_pending = session_usage.needsProfileRecovery(snapshot);
        if (recovery_pending) {
            const durable_recovery_pending = if (writable.state.usage) |usage|
                session_usage.needsProfileRecovery(usage)
            else
                false;
            const protected_updated_at_ms = if (durable_recovery_pending)
                writable.state.updated_at_ms
            else
                timestamp_ms;
            try self.writeUsageRecoveryPending(
                alloc,
                writable.active_id,
                protected_updated_at_ms,
                !durable_recovery_pending,
            );
        }
        return .{
            .recovery_pending = recovery_pending,
            .timestamp_ms = timestamp_ms,
        };
    }

    /// Completes the marker transition after the matching session checkpoint
    /// is durable.
    pub fn finishUsageRecoveryCheckpoint(
        self: Store,
        session_id: []const u8,
        checkpoint: UsageRecoveryCheckpoint,
    ) !void {
        if (!checkpoint.recovery_pending) {
            try self.clearUsageRecoveryPending(session_id);
        }
    }

    /// Records that this session has profile usage which is not yet proven
    /// durable in the profile ledger.
    pub fn markUsageRecoveryPending(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        protected_updated_at_ms: i64,
    ) !void {
        try self.writeUsageRecoveryPending(
            alloc,
            session_id,
            protected_updated_at_ms,
            true,
        );
    }

    fn writeUsageRecoveryPending(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        protected_updated_at_ms: i64,
        replace_existing: bool,
    ) !void {
        try validateSessionId(session_id);
        if (protected_updated_at_ms < 0) return error.InvalidSessionFormat;
        if (self.canonical_root.mode != .writable) {
            return error.SessionStoreReadOnly;
        }
        _ = self.canonical_root.sessions orelse
            return error.SessionStoreUnavailable;
        var profile = try openUsageRecoveryProfileRoot(self.home_dir) orelse
            return error.SessionStoreUnavailable;
        defer profile.close();
        var recovery = try io_mod.openOrCreateVerifiedPrivateDir(
            &profile,
            usage_recovery_dir,
        );
        defer recovery.close();
        const existing = validateUsageRecoveryMarker(
            &recovery,
            session_id,
        ) catch |err| switch (err) {
            error.UsageRecoveryMarkerNotFound => null,
            else => return err,
        };
        if (!replace_existing and existing != null) return;
        if (existing) |timestamp_ms| {
            if (timestamp_ms == protected_updated_at_ms) return;
        }
        const marker_bytes = try std.fmt.allocPrint(
            alloc,
            "{s}{d}\n",
            .{ usage_recovery_marker_prefix, protected_updated_at_ms },
        );
        defer mem_utils.free(alloc, marker_bytes);
        try io_mod.durableReplaceVerified(
            alloc,
            &recovery,
            session_id,
            marker_bytes,
        );
    }

    /// Clears a session's recovery marker only after its settled checkpoint is
    /// durable. Missing markers are already clear.
    pub fn clearUsageRecoveryPending(
        self: Store,
        session_id: []const u8,
    ) !void {
        try validateSessionId(session_id);
        if (self.canonical_root.mode != .writable) {
            return error.SessionStoreReadOnly;
        }
        _ = self.canonical_root.sessions orelse
            return error.SessionStoreUnavailable;
        var recovery = try openUsageRecoveryDir(self.home_dir) orelse return;
        defer recovery.close();
        _ = validateUsageRecoveryMarker(&recovery, session_id) catch |err| switch (err) {
            error.UsageRecoveryMarkerNotFound => return,
            else => return err,
        };
        recovery.dir.deleteFile(io_mod.getIo(), session_id) catch |err| switch (err) {
            error.FileNotFound => return,
            error.NotDir, error.SymLinkLoop => return error.InvalidUsageRecoveryIndex,
            else => return err,
        };
        try io_mod.syncVerifiedDir(recovery.dir);
    }

    /// Returns the bounded durable recovery marker set. The caller owns every
    /// entry and the list.
    pub fn listUsageRecoverySessions(
        self: Store,
        alloc: Allocator,
    ) !std.ArrayList(UsageRecoverySession) {
        var recovery = try openUsageRecoveryDir(self.home_dir) orelse
            return std.ArrayList(UsageRecoverySession).empty;
        defer recovery.close();

        var marked: std.ArrayList(UsageRecoverySession) = .empty;
        errdefer {
            for (marked.items) |*entry| entry.deinit(alloc);
            marked.deinit(alloc);
        }
        var iter = recovery.dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (entry.kind != .file or
                marked.items.len == max_usage_recovery_sessions)
            {
                return error.InvalidUsageRecoveryIndex;
            }
            validateSessionId(entry.name) catch
                return error.InvalidUsageRecoveryIndex;
            const protected_updated_at_ms = validateUsageRecoveryMarker(
                &recovery,
                entry.name,
            ) catch return error.InvalidUsageRecoveryIndex;
            const marker_stat = try recovery.dir.statFile(
                io_mod.getIo(),
                entry.name,
                .{ .follow_symlinks = false },
            );
            try marked.append(alloc, .{
                .id = try mem_utils.dupe(alloc, entry.name),
                .protected_updated_at_ms = protected_updated_at_ms,
                .marker_modified_at_ns = marker_stat.mtime.nanoseconds,
            });
        }
        sort_utils.sort(UsageRecoverySession, marked.items, {}, struct {
            fn lessThan(
                _: void,
                left: UsageRecoverySession,
                right: UsageRecoverySession,
            ) bool {
                return std.mem.order(u8, left.id, right.id) == .lt;
            }
        }.lessThan);
        return marked;
    }

    pub fn usageCheckpointModifiedAtNs(
        self: Store,
        session_id: []const u8,
    ) !?i128 {
        var session_dir = self.openSessionDir(session_id) catch |err| switch (err) {
            error.SessionNotFound => return null,
            else => return err,
        };
        defer session_dir.close();
        const stat = session_dir.dir.statFile(
            io_mod.getIo(),
            session_usage_sidecar.sidecar_file,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (stat.kind != .file or stat.nlink != 1) return error.SessionPathUnsafe;
        return stat.mtime.nanoseconds;
    }

    /// Reads a session's saved usage without loading its conversation.
    /// Unreadable accounting yields an incomplete snapshot, as on resume.
    pub fn loadUsageCheckpoint(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !session_usage.Snapshot {
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        return session_usage_sidecar.loadConversation(alloc, &session_dir, session_id, 0);
    }

    /// Lists readable sessions for this store's workspace newest-first. Caller frees each item and the list.
    pub fn listForWorkspace(self: Store, alloc: Allocator) anyerror!std.ArrayList(SessionSummary) {
        const scan = try self.scanSessionSummariesWithDiagnostics(alloc, .read_only_list, .{});
        var summaries = scan.summaries;
        errdefer freeSummaries(alloc, &summaries);
        retainWorkspaceSummaries(alloc, &summaries, self.workspace_root);
        return summaries;
    }

    pub fn listSessionPage(
        self: Store,
        alloc: Allocator,
        scope: SessionListScope,
        continuation: ?ResumableSessionContinuation,
        limit: usize,
    ) ListWorkspacePageError!SessionListPage {
        if (limit == 0 or limit > session_list_max_limit) {
            return error.InvalidSessionListLimit;
        }
        const workspace_root: ?[]const u8 = switch (scope) {
            .current_workspace => self.workspace_root,
            .all_workspaces => null,
        };
        var scan = self.scanSessionSummariesWithDiagnostics(alloc, .read_only_list, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SessionStoreUnavailable,
        };
        defer scan.deinit(alloc);
        var page = sessionListPageFromSummaries(
            alloc,
            scan.summaries.items,
            workspace_root,
            continuation,
            limit,
        ) catch return error.OutOfMemory;
        page.skipped_invalid = scan.skipped_invalid;
        return page;
    }

    /// Lists up to ten resumable sessions after filtering the current and empty sessions.
    pub fn listResumablePage(
        self: Store,
        alloc: Allocator,
        active_id: ?[]const u8,
        continuation: ?ResumableSessionContinuation,
    ) !ResumableSessionPage {
        return self.listResumablePageForScope(
            alloc,
            .all_workspaces,
            active_id,
            continuation,
        );
    }

    pub fn listResumableWorkspacePage(
        self: Store,
        alloc: Allocator,
        active_id: ?[]const u8,
        continuation: ?ResumableSessionContinuation,
    ) !ResumableSessionPage {
        return self.listResumablePageForScope(
            alloc,
            .current_workspace,
            active_id,
            continuation,
        );
    }

    fn listResumablePageForScope(
        self: Store,
        alloc: Allocator,
        scope: ResumableSessionScope,
        active_id: ?[]const u8,
        continuation: ?ResumableSessionContinuation,
    ) !ResumableSessionPage {
        return self.listResumablePageFromDiscoveryForScope(alloc, scope, active_id, continuation);
    }

    /// Rewrites the cached title for one indexed session. The index freezes
    /// display metadata once present, so a rename must update it here or the
    /// resume picker keeps serving the previously derived title.
    fn listResumablePageFromDiscoveryForScope(
        self: Store,
        alloc: Allocator,
        scope: ResumableSessionScope,
        active_id: ?[]const u8,
        continuation: ?ResumableSessionContinuation,
    ) !ResumableSessionPage {
        var summaries = try self.scanSessionSummaries(alloc, .read_only_list);
        defer freeSummaries(alloc, &summaries);
        return try self.resumablePageFromSummariesForScope(
            alloc,
            scope,
            summaries.items,
            active_id,
            continuation,
        );
    }

    fn resumablePageFromSummariesForScope(
        self: Store,
        alloc: Allocator,
        scope: ResumableSessionScope,
        summaries: []const SessionSummary,
        active_id: ?[]const u8,
        continuation: ?ResumableSessionContinuation,
    ) !ResumableSessionPage {
        const workspace_root = switch (scope) {
            .all_workspaces => null,
            .current_workspace => self.workspace_root,
        };
        return try resumablePageFromSummaries(
            alloc,
            summaries,
            workspace_root,
            active_id,
            continuation,
            self.resume_page_limit,
        );
    }

    /// Fills display metadata from an existing frozen sidecar so hydration
    /// replays the event log only when no sidecar is readable.
    /// Returns the single newest readable session summary, or
    /// `error.NoSavedSessions`. Caller owns it.
    pub fn latestReadOnlySummary(
        self: Store,
        alloc: Allocator,
    ) !SessionSummary {
        var summaries = try self.scanSessionSummaries(
            alloc,
            .global_read_only_last,
        );
        defer summaries.deinit(alloc);
        if (summaries.items.len == 0) return error.NoSavedSessions;
        const latest = summaries.orderedRemove(0);
        for (summaries.items) |*summary| summary.deinit(alloc);
        return latest;
    }

    /// Returns the newest readable session summary for this store's workspace, or
    /// `error.NoSavedSessions`. Caller owns it.
    pub fn latestReadOnlyWorkspaceSummary(
        self: Store,
        alloc: Allocator,
    ) !SessionSummary {
        return self.latestReadOnlyWorkspaceSummaryFor(
            alloc,
            self.workspace_root,
        );
    }

    fn latestReadOnlyWorkspaceSummaryFor(
        self: Store,
        alloc: Allocator,
        workspace_root: []const u8,
    ) !SessionSummary {
        var scan = try self.scanSessionSummariesWithDiagnostics(
            alloc,
            .global_read_only_last,
            .{ .probe_managed_children = true },
        );
        defer scan.summaries.deinit(alloc);
        retainWorkspaceSummaries(alloc, &scan.summaries, workspace_root);
        if (scan.summaries.items.len == 0) {
            if (scan.skipped_invalid > 0) return error.NoReadableSessions;
            return error.NoSavedSessions;
        }
        const latest = scan.summaries.orderedRemove(0);
        for (scan.summaries.items) |*summary| summary.deinit(alloc);
        return latest;
    }

    fn scanSessionSummaries(
        self: Store,
        alloc: Allocator,
        mode: DiscoveryMode,
    ) !std.ArrayList(SessionSummary) {
        const scan = try self.scanSessionSummariesWithDiagnostics(alloc, mode, .{ .probe_managed_children = true });
        return scan.summaries;
    }

    /// Scans session directories into summaries, optionally checking child
    /// visibility or probing for managed children owned by each session.
    fn scanSessionSummariesWithDiagnostics(
        self: Store,
        alloc: Allocator,
        mode: DiscoveryMode,
        options: struct {
            probe_managed_children: bool = false,
            exclude_managed_children: bool = false,
        },
    ) !SessionSummaryScan {
        var scan = SessionSummaryScan{};
        errdefer scan.deinit(alloc);
        var iter = self.readOnlyCandidates();
        iter.mode = mode;
        while (try iter.next(alloc)) |value| {
            var candidate = value;
            if (options.exclude_managed_children) {
                const internal = subagent_child_state.isDiscoveredManagedChildSession(
                    self,
                    alloc,
                    candidate.summary.id,
                    candidate.subagent_child,
                ) catch |err| switch (err) {
                    error.OutOfMemory => {
                        candidate.deinit(alloc);
                        return err;
                    },
                    else => hidden: {
                        logDiscoveryError(mode, candidate.summary.id, err);
                        break :hidden true;
                    },
                };
                if (internal) {
                    candidate.deinit(alloc);
                    continue;
                }
            }
            if (options.probe_managed_children) {
                candidate.summary.has_managed_children =
                    self.sessionHasManagedChildren(alloc, candidate.summary.id) catch |err| switch (err) {
                        error.OutOfMemory => {
                            candidate.deinit(alloc);
                            return error.OutOfMemory;
                        },
                        else => false,
                    };
            }
            scan.summaries.append(alloc, candidate.summary) catch |err| {
                candidate.deinit(alloc);
                return err;
            };
            candidate.summary = undefined;
        }
        scan.skipped_invalid = iter.skipped_invalid;
        sortSummariesNewestFirst(scan.summaries.items);
        if (mode == .global_read_only_last and scan.summaries.items.len > 0) {
            logDiscoverySelected(mode, scan.summaries.items[0].id);
        }
        return scan;
    }

    /// Read-only parent-content probe shared by resume scans and host picker
    /// filtering. A general list intentionally does not open these indexes.
    pub fn sessionHasManagedChildren(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !bool {
        var capability = try self.openListedChildCapabilityReadOnly(
            alloc,
            session_id,
        );
        defer capability.deinit();
        var file = capability.openFileReadOnly(
            alloc,
            .subagent_control,
            "children.json",
        ) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, 512 * 1024);
        defer mem_utils.free(alloc, bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSubagentState;
        const children = parsed.value.object.get("children") orelse
            return error.InvalidSubagentState;
        if (children != .array or children.array.items.len > 256) {
            return error.InvalidSubagentState;
        }
        return children.array.items.len != 0;
    }

    /// Runs `doctor` over every session and returns one diagnostic per problem
    /// found. Caller frees the list.
    pub fn inspectForDoctor(
        self: Store,
        alloc: Allocator,
    ) !std.ArrayList(DoctorDiagnostic) {
        var result = try self.inspectForDoctorReport(alloc, null);
        return result.takeDiagnostics();
    }

    /// Runs `doctor` over up to `max_valid_sessions` valid session directories.
    /// Caller frees the returned result.
    pub fn inspectForDoctorBounded(
        self: Store,
        alloc: Allocator,
        max_valid_sessions: usize,
    ) !DoctorInspectionResult {
        return self.inspectForDoctorReport(alloc, max_valid_sessions);
    }

    fn inspectForDoctorReport(
        self: Store,
        alloc: Allocator,
        max_valid_sessions: ?usize,
    ) !DoctorInspectionResult {
        var result: DoctorInspectionResult = .{};
        errdefer result.deinit(alloc);
        if (self.canonical_root.sessions == null) return result;

        var iterator = self.canonical_root.sessions.?.dir.iterate();
        while (try iterator.next(io_mod.getIo())) |entry| {
            if (entry.kind != .directory) continue;
            validateSessionId(entry.name) catch continue;
            if (max_valid_sessions) |limit| {
                if (result.inspected_count >= limit) {
                    result.truncated = true;
                    break;
                }
            }
            result.inspected_count += 1;
            var session_dir = self.openSessionDir(entry.name) catch |err| {
                try appendDoctorDiagnostic(
                    &result.diagnostics,
                    alloc,
                    entry.name,
                    if (err == error.SessionPathUnsafe) .unsafe_path else .canonical_state_invalid,
                    null,
                );
                continue;
            };
            inspectDoctorSession(
                self.ctx(),
                alloc,
                &result.diagnostics,
                &session_dir,
                entry.name,
            ) catch |err| {
                session_dir.close();
                if (err == error.OutOfMemory) return err;
                try appendDoctorDiagnostic(
                    &result.diagnostics,
                    alloc,
                    entry.name,
                    if (err == error.SessionPathUnsafe) .unsafe_path else .canonical_state_invalid,
                    null,
                );
                continue;
            };
            session_dir.close();
        }
        return result;
    }

    /// Opens the named session writable and deletes its orphaned artifacts,
    /// returning a report of what was removed.
    pub fn cleanupForDoctor(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
    ) !session_log.CleanupReport {
        var writable_store = try Store.initFromHome(
            alloc,
            self.home_dir,
            self.workspace_root,
        );
        defer writable_store.deinit(alloc);
        var loaded = try writable_store.resumeForWrite(alloc, session_id);
        defer loaded.deinit(alloc);
        return .{};
    }

    fn openSessionDir(
        self: Store,
        session_id: []const u8,
    ) !io_mod.VerifiedDir {
        try validateSessionId(session_id);
        const sessions = self.canonical_root.sessions orelse
            return error.SessionNotFound;
        var dir = sessions.dir.openDir(io_mod.getIo(), session_id, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        errdefer dir.close(io_mod.getIo());
        const stat = try dir.stat(io_mod.getIo());
        if (stat.kind != .directory) return error.SessionPathUnsafe;
        return .{ .dir = dir };
    }

    fn resumeExactForWrite(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        workspace_root: []const u8,
        allow_rebind: bool,
        options: ResumeOptions,
    ) !LoadedWritableSession {
        try validateSessionId(session_id);
        var root = self.canonical_root;
        const loaded = root.resumeForWrite(alloc, session_id, options.log) catch |err| switch (err) {
            error.UnsupportedSessionSchema => {
                var session_dir = try self.openSessionDir(session_id);
                defer session_dir.close();
                // A creation that never published metadata is absent, not another schema.
                if (try only_unpublished_creation(&session_dir, false)) return error.SessionNotFound;
                return err;
            },
            else => return err,
        };
        return self.finishWorkspaceResume(
            alloc,
            loaded,
            workspace_root,
            allow_rebind,
        );
    }

    fn finishWorkspaceResume(
        self: Store,
        alloc: Allocator,
        loaded_value: LoadedWritableSession,
        workspace_root: []const u8,
        allow_rebind: bool,
    ) !LoadedWritableSession {
        var loaded = loaded_value;
        errdefer loaded.deinit(alloc);
        try resolveSessionSnapshotLocators(
            alloc,
            loaded.state.history,
            if (loaded.state.recovery_checkpoint) |*checkpoint| checkpoint else null,
            self.sessions_dir,
            loaded.active_id,
        );

        if (std.mem.eql(u8, loaded.state.workspace_root, workspace_root)) {
            return loaded;
        }
        if (!allow_rebind) {
            return session_log.failLoadedWritableSession(error.SessionTargetChanged);
        }

        const rebound = session_log.SessionUpdate{ .workspace_rebound = .{
            .previous_workspace_root = loaded.state.workspace_root,
            .workspace_root = @constCast(workspace_root),
        } };
        _ = try loaded.appendEvent(
            alloc,
            rebound,
            io_mod.milliTimestamp(),
        );
        return loaded;
    }

    fn only_unpublished_creation(session_dir: *io_mod.VerifiedDir, allow_metadata: bool) !bool {
        if (try authority_module.entryExistsRelative(session_dir, "events.jsonl")) return false;
        var dir = try session_dir.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true });
        defer dir.close(io_mod.getIo());
        var entries = dir.iterate();
        while (try entries.next(io_mod.getIo())) |entry| {
            if (entry.kind != .file) return false;
            const is_lock = std.mem.eql(u8, entry.name, "session.lock");
            const is_metadata = allow_metadata and std.mem.eql(u8, entry.name, "session.json");
            // The owner liveness marker says nothing about publication state.
            const is_owner_live = std.mem.eql(u8, entry.name, session_log.owner_live_file);
            const prefix = ".session.json.tmp.";
            if (!is_lock and !is_metadata and !is_owner_live) {
                if (entry.name.len != prefix.len + 32 or !std.mem.startsWith(u8, entry.name, prefix)) return false;
                for (entry.name[prefix.len..]) |byte| if (!std.ascii.isHex(byte)) return false;
            }
            const stat = try dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
            if (stat.kind != .file or stat.nlink != 1 or (is_lock and stat.size != 0)) return false;
        }
        return true;
    }

    /// `require_content` applies `SessionSummary.hasResumableContent`; writable
    /// `.last` resume keeps main's ranking, which includes empty sessions.
    fn selectWritableLastId(
        self: Store,
        alloc: Allocator,
        workspace_root: []const u8,
        require_content: bool,
    ) !?[]u8 {
        try validateWorkspaceRoot(workspace_root);
        const sessions = self.canonical_root.sessions orelse return null;
        var selected: ?WritableCandidate = null;
        var candidate_error: ?anyerror = null;
        defer if (selected) |*candidate| candidate.deinit(alloc);
        var dir = try sessions.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io_mod.getIo());
        var iter = dir.iterate();
        while (try iter.next(io_mod.getIo())) |entry| {
            if (entry.kind != .directory) continue;
            validateSessionId(entry.name) catch continue;
            var candidate = self.resolveWritableCandidate(
                alloc,
                entry.name,
                workspace_root,
            ) catch |err| {
                logDiscoveryError(.workspace_writable_last, entry.name, err);
                if (err == error.OutOfMemory or err == error.Cancelled) return err;
                candidate_error = err;
                continue;
            } orelse continue;
            if (!std.mem.eql(u8, candidate.workspace_root, workspace_root)) {
                candidate.deinit(alloc);
                continue;
            }
            if (require_content and !candidate.has_content) {
                // A confirmed Dream plan or saved comic is durable user work
                // even without a root turn, exactly as pristine cleanup keeps it.
                const retained = self.sessionHasRetainedWork(alloc, candidate.id) catch |err| switch (err) {
                    error.OutOfMemory => {
                        candidate.deinit(alloc);
                        return err;
                    },
                    else => false,
                };
                if (!retained) {
                    telemetry.log(.debug, "session", .{}, "latest selection excluded empty session id={s}", .{candidate.id});
                    candidate.deinit(alloc);
                    continue;
                }
            }
            const internal = subagent_child_state.isDiscoveredManagedChildSession(
                self,
                alloc,
                candidate.id,
                candidate.subagent_child,
            ) catch |err| {
                logDiscoveryError(.workspace_writable_last, candidate.id, err);
                candidate.deinit(alloc);
                if (err == error.OutOfMemory or err == error.Cancelled) return err;
                candidate_error = err;
                continue;
            };
            if (internal) {
                telemetry.log(.debug, "session", .{}, "latest selection excluded internal child id={s}", .{candidate.id});
                candidate.deinit(alloc);
                continue;
            }
            if (selected == null or writableCandidateNewer(candidate, selected.?)) {
                if (selected) |*old| old.deinit(alloc);
                selected = candidate;
            } else {
                candidate.deinit(alloc);
            }
        }
        if (selected) |candidate| {
            logDiscoverySelected(.workspace_writable_last, candidate.id);
            return try mem_utils.dupe(alloc, candidate.id);
        }
        if (candidate_error) |err| return err;
        return null;
    }

    fn sessionHasRetainedWork(self: Store, alloc: Allocator, session_id: []const u8) !bool {
        const has_children = self.sessionHasManagedChildren(alloc, session_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        };
        if (has_children) return true;
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        return try hasDurableDreamSidecar(session_dir.dir) or try hasDurableComicArtifacts(session_dir.dir, null);
    }

    fn resolveWritableCandidate(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        workspace_root: []const u8,
    ) !?WritableCandidate {
        var session_dir = try self.openSessionDir(session_id);
        defer session_dir.close();
        var metadata = (try session_log.readConversationMetadata(alloc, &session_dir)) orelse {
            if (try only_unpublished_creation(&session_dir, false)) {
                telemetry.log(.warn, "session", .{}, "latest selection retained incomplete creation id={s} disposition=skipped", .{session_id});
                return null;
            }
            return error.UnsupportedSessionSchema;
        };
        defer metadata.deinit();
        if (metadata.value.subagent_child and std.mem.eql(u8, metadata.value.id, session_id)) {
            telemetry.log(.debug, "session", .{}, "latest selection excluded internal child id={s}", .{session_id});
            return null;
        }
        if (std.mem.eql(u8, metadata.value.id, session_id) and
            try only_unpublished_creation(&session_dir, true))
        {
            telemetry.log(.warn, "session", .{}, "latest selection retained incomplete creation id={s} disposition=skipped", .{session_id});
            return null;
        }
        return try discovery.writable_conversation_candidate(
            alloc,
            &session_dir,
            session_id,
            metadata.value,
            workspace_root,
        );
    }

    fn openWritableSessionDir(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        session_lock_deadline_ms: u64,
    ) !session_log.WritableSessionDir {
        const sessions = self.canonical_root.sessions orelse
            return error.SessionStoreUnavailable;
        var dir = sessions.dir.openDir(io_mod.getIo(), session_id, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
            else => return err,
        };
        prepareWritableSessionDir(dir) catch |err| {
            dir.close(io_mod.getIo());
            return err;
        };
        var verified = io_mod.VerifiedDir{ .dir = dir };
        var writer_lock = io_mod.acquireTimedAdvisoryLock(
            &verified,
            "session.lock",
            session_lock_deadline_ms,
        ) catch |err| {
            dir.close(io_mod.getIo());
            return switch (err) {
                error.LockBusy => error.SessionBusy,
                error.LockUnsupported => error.SessionLockUnsupported,
                else => err,
            };
        };
        const owned_id = mem_utils.dupe(alloc, session_id) catch |err| {
            writer_lock.release();
            dir.close(io_mod.getIo());
            return err;
        };
        var writable = session_log.WritableSessionDir{
            .dir = verified,
            .writer_lock = writer_lock,
            .session_id = owned_id,
        };
        writable.trackOwnerLiveness(alloc);
        return writable;
    }

    /// Copies a validated conversation prefix to a new session. The source is
    /// locked for the read and is never modified.
    pub fn recoverSessionCopy(
        self: Store,
        alloc: Allocator,
        session_id: []const u8,
        options: session_log.Options,
    ) !SessionRecoveryResult {
        try validateSessionId(session_id);
        var source = try self.openWritableSessionDir(
            alloc,
            session_id,
            options.session_lock_deadline_ms,
        );
        defer source.deinit(alloc);
        var metadata = (session_log.readConversationMetadata(alloc, &source.dir) catch |err| switch (err) {
            error.InvalidSessionMetadata, error.InvalidSessionFormat => return error.SessionRecoveryBoundaryInvalid,
            else => return err,
        }) orelse return error.SessionRecoveryRequiresCurrentSchema;
        defer metadata.deinit();
        if (!std.mem.eql(u8, metadata.value.id, session_id)) return error.SessionRecoveryBoundaryInvalid;
        if (metadata.value.subagent_child) return error.SessionNotFound;
        const recovery = session_log.classify_conversation_recovery(alloc, &source.dir, session_id) catch |err| {
            if (err == error.SessionRecoveryNotNeeded) {
                var healthy = try self.loadReadOnly(alloc, session_id);
                healthy.deinit(alloc);
            }
            return err;
        };
        const current_boundary = recovery.boundary;
        const usage_incomplete = recovery.usage_incomplete;
        var recovered = try session_log.load_conversation_recovery_state(alloc, &source.dir, session_id, current_boundary);
        defer recovered.deinit(alloc);
        try resolveSessionSnapshotLocators(
            alloc,
            recovered.history,
            if (recovered.recovery_checkpoint) |*checkpoint| checkpoint else null,
            self.sessions_dir,
            session_id,
        );
        const source_dir_path = try sessionDirPath(
            alloc,
            self.sessions_dir,
            session_id,
        );
        defer mem_utils.free(alloc, source_dir_path);
        var source_children = try session_child_store.SessionChildCapability.init(
            alloc,
            source.dir.dir,
            source_dir_path,
            .read_only,
        );
        defer source_children.deinit();
        if (try subagent_child_state.capabilityHasManagedChildMarker(alloc, &source_children)) {
            return error.SessionNotFound;
        }

        const source_id = try mem_utils.dupe(alloc, recovered.id);
        errdefer mem_utils.free(alloc, source_id);
        const recovered_id = try generateSessionId(alloc);
        errdefer mem_utils.free(alloc, recovered_id);
        const replacement_id = try mem_utils.dupe(alloc, recovered_id);
        mem_utils.free(alloc, recovered.id);
        recovered.id = replacement_id;

        var initial = try recovered.dupe(alloc);
        defer initial.deinit(alloc);
        var staging_lock = try self.acquireRecoveryStagingLock(
            options.session_lock_deadline_ms,
        );
        defer staging_lock.release();
        var staging_root = try self.initRecoveryStagingRoot(alloc);
        defer self.deinitRecoveryStagingRoot(alloc, &staging_root);
        try cleanupAbandonedRecoveryStages(&staging_root);
        var target = try self.startRecoveryStagedSession(
            alloc,
            &staging_root,
            initial,
            options,
        );
        var target_owned = true;
        var target_promoted = false;
        errdefer if (target_owned) {
            if (target_promoted) {
                target.deinit(alloc);
            } else {
                const disposition = discardRecoveryStagedSession(
                    &staging_root,
                    alloc,
                    &target,
                );
                if (disposition != .discarded) {
                    telemetry.event(.info, "session", "session_recovery_unpublished_target_cleanup", .{}, "disposition={s}", .{@tagName(disposition)});
                }
            }
            target_owned = false;
        };

        if (recovered.usage == null) {
            if (target.state.usage) |usage| {
                // Keep the normal new-session default when optional usage is absent.
                recovered.usage = try session_usage.dupeSnapshotOwned(alloc, usage);
            }
        }

        const staged_target_dir = try sessionDirPath(
            alloc,
            staging_root.display_root,
            recovered_id,
        );
        defer mem_utils.free(alloc, staged_target_dir);
        const staged_target_images = try std.fs.path.join(
            alloc,
            &.{ staged_target_dir, "images" },
        );
        defer mem_utils.free(alloc, staged_target_images);
        const target_dir = try sessionDirPath(
            alloc,
            self.sessions_dir,
            recovered_id,
        );
        defer mem_utils.free(alloc, target_dir);
        const target_images = try std.fs.path.join(
            alloc,
            &.{ target_dir, "images" },
        );
        defer mem_utils.free(alloc, target_images);
        try copyRecoveredImageSnapshots(
            alloc,
            recovered.history,
            if (recovered.recovery_checkpoint) |*checkpoint| checkpoint else null,
            staged_target_images,
        );
        try rebaseRecoveredImageSnapshots(
            alloc,
            recovered.history,
            if (recovered.recovery_checkpoint) |*checkpoint| checkpoint else null,
            staged_target_images,
            target_images,
        );
        const contains_unverified_artifacts = try copyRecoveredManagedChildren(
            alloc,
            recovered.history,
            if (recovered.recovery_checkpoint) |*checkpoint| checkpoint else null,
            &source_children,
            target.child_capability orelse
                return error.SessionChildStoreFailed,
        );
        try canonicalizeRecoveredCheckpointFilePresentations(
            alloc,
            &recovered,
            target.state,
        );
        try session_user_meta.copyUsers(alloc, &source.dir, &target.log.dir);
        try session_log.copy_conversation_recovery_prefix(alloc, &source.dir, &target.log.dir, current_boundary);
        if (metadata.value.title) |title| _ = try target.renameConversation(alloc, title);
        const promotion = self.promoteRecoveryStagedSession(
            &staging_root,
            recovered_id,
        ) catch |err| {
            telemetry.event(.err, "session", "session_recovery_target_promotion_failed", .{}, "target={s} err={s}", .{ recovered_id, @errorName(err) });
            return error.SessionRecoveryIndeterminate;
        };
        target_promoted = true;
        if (promotion == .indeterminate) {
            target.deinit(alloc);
            target_owned = false;
            return .{
                .source_session_id = source_id,
                .recovered_session_id = recovered_id,
                .history_len = recovered.history.len,
                .usage_incomplete = usage_incomplete,
                .status = .indeterminate,
            };
        }
        target.deinit(alloc);
        target_owned = false;

        var verified = self.loadReadOnly(alloc, recovered_id) catch |err| {
            telemetry.event(.warn, "session", "session_recovery_target_indeterminate", .{}, "target={s} verify_err={s}", .{ recovered_id, @errorName(err) });
            return .{
                .source_session_id = source_id,
                .recovered_session_id = recovered_id,
                .history_len = recovered.history.len,
                .usage_incomplete = usage_incomplete,
                .status = .indeterminate,
            };
        };
        defer verified.deinit(alloc);
        if (!try session_log.durableStatesEqual(verified, recovered)) {
            return .{
                .source_session_id = source_id,
                .recovered_session_id = recovered_id,
                .history_len = recovered.history.len,
                .usage_incomplete = usage_incomplete,
                .status = .indeterminate,
            };
        }

        return .{
            .source_session_id = source_id,
            .recovered_session_id = recovered_id,
            .history_len = recovered.history.len,
            .usage_incomplete = usage_incomplete,
            .status = if (contains_unverified_artifacts)
                .recovered_with_unverified_artifacts
            else
                .recovered,
        };
    }
};

pub const PristineDiscardDisposition = enum {
    discarded,
    retained,
    indeterminate,
};

const RecoveryPromotionStatus = enum {
    promoted,
    indeterminate,
};

fn copyRecoveredImageSlice(
    alloc: Allocator,
    images: []core_types.ImageAttachment,
    target_images: []const u8,
) !void {
    for (images) |*image| {
        if (image.snapshot_path == null) continue;
        const copied = image_attachments.copyVerifiedImageAttachmentToDir(
            alloc,
            image.*,
            image.id,
            target_images,
        ) catch |err| switch (err) {
            error.FileNotFound,
            error.InvalidImageId,
            error.MissingImageSnapshot,
            error.InvalidImageSnapshotDigest,
            error.NotRegularFile,
            error.ImageTooLarge,
            error.ImageSnapshotCorrupt,
            error.UnsupportedImageType,
            error.ImageSnapshotMediaTypeMismatch,
            => return error.SessionRecoveryBoundaryInvalid,
            else => return err,
        };
        core_types.freeImageAttachment(alloc, image.*);
        image.* = copied;
    }
}

fn copyRecoveredImageSnapshots(
    alloc: Allocator,
    history: []session.HistoryTurn,
    recovery_checkpoint: ?*session_codec.RecoveryCheckpoint,
    target_images: []const u8,
) !void {
    for (history) |*turn| {
        const images = switch (turn.*) {
            .compacted_summary => |*entry| entry.frames,
            .assistant => |*entry| entry.user.images,
            .interrupted => |*entry| entry.user.images,
        };
        try copyRecoveredImageSlice(alloc, images, target_images);
    }
    if (recovery_checkpoint) |checkpoint| {
        try copyRecoveredImageSlice(alloc, checkpoint.user.images, target_images);
    }
}

fn rebaseRecoveredImageSlice(
    alloc: Allocator,
    images: []core_types.ImageAttachment,
    staged_images: []const u8,
    target_images: []const u8,
) !void {
    for (images) |*image| {
        const staged_path = image.snapshot_path orelse continue;
        const parent = std.fs.path.dirname(staged_path) orelse
            return error.SessionRecoveryBoundaryInvalid;
        if (!std.mem.eql(u8, parent, staged_images)) {
            return error.SessionRecoveryBoundaryInvalid;
        }
        const leaf = std.fs.path.basename(staged_path);
        const target_path = try std.fs.path.join(
            alloc,
            &.{ target_images, leaf },
        );
        mem_utils.free(alloc, staged_path);
        image.snapshot_path = target_path;
    }
}

fn rebaseRecoveredImageSnapshots(
    alloc: Allocator,
    history: []session.HistoryTurn,
    recovery_checkpoint: ?*session_codec.RecoveryCheckpoint,
    staged_images: []const u8,
    target_images: []const u8,
) !void {
    for (history) |*turn| {
        const images = switch (turn.*) {
            .compacted_summary => continue,
            .assistant => |*entry| entry.user.images,
            .interrupted => |*entry| entry.user.images,
        };
        try rebaseRecoveredImageSlice(alloc, images, staged_images, target_images);
    }
    if (recovery_checkpoint) |checkpoint| {
        try rebaseRecoveredImageSlice(
            alloc,
            checkpoint.user.images,
            staged_images,
            target_images,
        );
    }
}

fn committedFilePresentationIdentityEqual(
    first: core_types.CommittedFilePresentation,
    second: core_types.CommittedFilePresentation,
) bool {
    if (!std.mem.eql(u8, first.path, second.path) or
        first.kind != second.kind or
        first.additions != second.additions or
        first.deletions != second.deletions or
        first.truncated != second.truncated or
        first.lines.len != second.lines.len or
        (first.lifecycle_id == null) != (second.lifecycle_id == null))
    {
        return false;
    }
    for (first.lines, second.lines) |first_line, second_line| {
        if (first_line.kind != second_line.kind or
            first_line.old_line != second_line.old_line or
            first_line.new_line != second_line.new_line or
            !std.mem.eql(u8, first_line.text, second_line.text))
        {
            return false;
        }
    }
    if (first.lifecycle_id) |first_lifecycle| {
        const second_lifecycle = second.lifecycle_id.?;
        if (first_lifecycle.turn_id != second_lifecycle.turn_id or
            !std.mem.eql(u8, first_lifecycle.call_id, second_lifecycle.call_id))
        {
            return false;
        }
    }
    return true;
}

fn canonicalizeRecoveredExecutionFilePresentations(
    alloc: Allocator,
    recovered: *core_types.ExecutionMemory,
    target: core_types.ExecutionMemory,
) !void {
    if (recovered.tool_steps.len != target.tool_steps.len) {
        return error.SessionRecoveryIndeterminate;
    }
    for (recovered.tool_steps, target.tool_steps) |*recovered_step, target_step| {
        if (recovered_step.tool_results.len != target_step.tool_results.len) {
            return error.SessionRecoveryIndeterminate;
        }
        for (recovered_step.tool_results, target_step.tool_results) |*recovered_result, target_result| {
            if (!std.mem.eql(u8, recovered_result.tool_call_id, target_result.tool_call_id) or
                (recovered_result.committed_file_presentation == null) !=
                    (target_result.committed_file_presentation == null))
            {
                return error.SessionRecoveryIndeterminate;
            }
            const target_presentation = target_result.committed_file_presentation orelse continue;
            const recovered_presentation = &recovered_result.committed_file_presentation.?;
            if (!committedFilePresentationIdentityEqual(
                recovered_presentation.*,
                target_presentation,
            )) {
                return error.SessionRecoveryIndeterminate;
            }
            const target_handle = target_presentation.content_handle orelse continue;
            const owned_handle = try mem_utils.dupe(alloc, target_handle);
            if (recovered_presentation.previous_content) |content| mem_utils.free(alloc, content);
            if (recovered_presentation.after_content) |content| mem_utils.free(alloc, content);
            if (recovered_presentation.content_handle) |handle| mem_utils.free(alloc, handle);
            recovered_presentation.previous_content = null;
            recovered_presentation.after_content = null;
            recovered_presentation.content_handle = owned_handle;
        }
    }
}

fn canonicalizeRecoveredCheckpointFilePresentations(
    alloc: Allocator,
    recovered: *session_codec.DurableSessionState,
    target: session_codec.DurableSessionState,
) !void {
    if ((recovered.recovery_checkpoint == null) != (target.recovery_checkpoint == null)) {
        return error.SessionRecoveryIndeterminate;
    }
    if (recovered.recovery_checkpoint) |*checkpoint| {
        try canonicalizeRecoveredExecutionFilePresentations(
            alloc,
            &checkpoint.execution,
            target.recovery_checkpoint.?.execution,
        );
    }
}

const RecoveredArtifactContract = enum {
    tool_output,
    tool_images,
    diff_content,
    command_replay,
    command_log,
};

fn isCommandLogHandle(handle: []const u8) bool {
    return std.mem.startsWith(u8, handle, "reirin-command-") and
        std.mem.endsWith(u8, handle, ".log");
}

fn recoveredCommandArtifactIsAuthenticated(
    contract: RecoveredArtifactContract,
    handle: []const u8,
) bool {
    return switch (contract) {
        .command_replay => command_replay_store.isReplayHandle(handle) and
            command_replay_store.hasContentDigest(handle),
        .command_log => isCommandLogHandle(handle) and
            artifact_digest.hasContentDigest(handle, ".log"),
        else => false,
    };
}

fn recoveredArtifactKind(
    contract: RecoveredArtifactContract,
) session_child_store.ManagedChildKind {
    return switch (contract) {
        .tool_output, .tool_images, .diff_content => .tool_results,
        .command_replay, .command_log => .command_artifacts,
    };
}

fn copyRecoveredExecutionManagedChildren(
    alloc: Allocator,
    execution: *core_types.ExecutionMemory,
    source: *session_child_store.SessionChildCapability,
    target: *session_child_store.SessionChildCapability,
    contains_unverified_artifacts: *bool,
) !void {
    for (execution.tool_steps) |*step| {
        for (step.tool_results) |*result| {
            if (result.tool_image_handle) |handle| {
                try copyRecoveredManagedChild(
                    alloc,
                    source,
                    target,
                    .tool_images,
                    handle,
                    null,
                    null,
                );
            }
            if (result.output_handle) |handle| {
                try copyRecoveredManagedChild(
                    alloc,
                    source,
                    target,
                    .tool_output,
                    handle,
                    null,
                    result.stored_output_bytes,
                );
            }
            if (result.committed_file_presentation) |presentation| {
                if (presentation.content_handle) |handle| {
                    try copyRecoveredManagedChild(
                        alloc,
                        source,
                        target,
                        .diff_content,
                        handle,
                        result.tool_call_id,
                        null,
                    );
                }
            }
            if (result.command_output_replay) |replay| {
                contains_unverified_artifacts.* =
                    (try copyRecoveredCommandReplay(
                        alloc,
                        source,
                        target,
                        replay,
                    )) or contains_unverified_artifacts.*;
            }
        }
    }
}

fn sanitizeOwnedContext(alloc: Allocator, state: *session_codec.DurableSessionState) void {
    state.permission_state.deinit(alloc);
    state.permission_state = .{};
    if (state.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    state.recovery_checkpoint = null;
    if (state.last_subagent_work_id) |id| mem_utils.free(alloc, id);
    state.last_subagent_work_id = null;
    if (state.usage) |*usage| usage.deinit(alloc);
    state.usage = null;
    state.total_input_tokens = 0;
    state.total_output_tokens = 0;
    state.subagent_child = true;
    for (state.history) |*turn| {
        const user = switch (turn.*) {
            .assistant => |*value| &value.user,
            .interrupted => |*value| &value.user,
            .compacted_summary => continue,
        };
        if (user.work_id) |id| mem_utils.free(alloc, id);
        user.work_id = null;
    }
}

fn requireOwnedChildWriter(alloc: Allocator, writer: *LoadedWritableSession, parent_id: []const u8) !void {
    try validateSessionId(parent_id);
    try writer.requireOwnedChildBoundary();
    if (!std.mem.eql(u8, writer.active_id, writer.state.id) or !std.mem.eql(u8, writer.active_id, writer.log.session_id)) return error.SnapshotOwnerMismatch;
    try requireOwnedChildMarker(alloc, try writer.childCapability(), parent_id);
}

fn requireOwnedChildMarker(alloc: Allocator, capability: *session_child_store.SessionChildCapability, parent_id: []const u8) !void {
    try validateSessionId(parent_id);
    var file = try capability.openFileReadOnly(alloc, .subagent_control, "owner.json");
    defer file.deinit();
    const bytes = try file.readToEnd(alloc, 4096);
    defer mem_utils.free(alloc, bytes);
    var parsed = try std.json.parseFromSlice(struct { schema_version: u8, parent_id: []const u8 }, alloc, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    if (parsed.value.schema_version != 1 or !std.mem.eql(u8, parsed.value.parent_id, parent_id)) return error.SnapshotOwnerMismatch;
}

/// Copies exactly the referenced result/replay/image closure, not background
/// logs, unselected branch artifacts, registries, recovery or execution grants.
/// Artifact bodies are streamed by the existing native result resolver.
pub fn copyOwnedContextArtifacts(alloc: Allocator, state: *session_codec.DurableSessionState, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir) !void {
    return copyOwnedContextArtifactsInner(alloc, state, source, target) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.ArtifactUnavailable,
    };
}

fn copyOwnedContextArtifactsInner(alloc: Allocator, state: *session_codec.DurableSessionState, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir) !void {
    var input = try session_child_store.SessionChildCapability.init(alloc, source.dir, "", .read_only);
    defer input.deinit();
    var output = try session_child_store.SessionChildCapability.init(alloc, target.dir, "", .writable);
    defer output.deinit();
    if (try copyRecoveredManagedChildren(alloc, state.history, null, &input, &output)) return error.ArtifactUnavailable;
    for (state.history) |*turn| {
        const images = switch (turn.*) {
            .assistant => |*value| value.user.images,
            .interrupted => |*value| value.user.images,
            .compacted_summary => |*value| value.frames,
        };
        for (images) |*image| {
            if (image.inline_data != null) {
                var verified = try image_attachments.loadVerifiedSnapshot(alloc, image.*, .{});
                verified.deinit(alloc);
                continue;
            }
            const stored = image.snapshot_path orelse return error.ArtifactUnavailable;
            const leaf = try canonicalSnapshotLeaf(image.*, stored);
            const relative = try mem_utils.dupe(alloc, stored);
            errdefer mem_utils.free(alloc, relative);
            var src = io_mod.VerifiedDir{ .dir = try source.dir.openDir(io_mod.getIo(), "images", .{ .iterate = true, .follow_symlinks = false }) };
            defer src.close();
            var dst = try io_mod.openOrCreateVerifiedPrivateDir(target, "images");
            defer dst.close();
            var file = try io_mod.openExistingRegularFile(src.dir, leaf, .read_only);
            defer file.close(io_mod.getIo());
            const bytes = try io_mod.readFileToEnd(alloc, &file, image_attachments.max_image_bytes);
            defer mem_utils.free(alloc, bytes);
            var candidate = image.*;
            candidate.inline_data = bytes;
            var verified = try image_attachments.loadVerifiedSnapshot(alloc, candidate, .{});
            verified.deinit(alloc);
            try io_mod.durableReplaceVerified(alloc, &dst, leaf, bytes);
            mem_utils.free(alloc, stored);
            image.snapshot_path = relative;
        }
    }
}

fn copyRecoveredManagedChildren(
    alloc: Allocator,
    history: []session.HistoryTurn,
    recovery_checkpoint: ?*session_codec.RecoveryCheckpoint,
    source: *session_child_store.SessionChildCapability,
    target: *session_child_store.SessionChildCapability,
) !bool {
    var contains_unverified_artifacts = false;
    for (history) |*turn| {
        const execution = switch (turn.*) {
            .compacted_summary => continue,
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
        };
        try copyRecoveredExecutionManagedChildren(
            alloc,
            execution,
            source,
            target,
            &contains_unverified_artifacts,
        );
        if (turn.* == .interrupted) {
            const presentation = if (turn.interrupted.cancelled_command) |*value|
                value
            else
                continue;
            if (presentation.output_replay) |replay| {
                contains_unverified_artifacts =
                    (try copyRecoveredCommandReplay(
                        alloc,
                        source,
                        target,
                        replay,
                    )) or contains_unverified_artifacts;
            }
            if (presentation.command_artifact_handle) |handle| {
                const authenticated = recoveredCommandArtifactIsAuthenticated(
                    .command_log,
                    handle,
                );
                try copyRecoveredManagedChild(
                    alloc,
                    source,
                    target,
                    .command_log,
                    handle,
                    null,
                    null,
                );
                if (!authenticated) contains_unverified_artifacts = true;
            }
        }
    }
    if (recovery_checkpoint) |checkpoint| {
        try copyRecoveredExecutionManagedChildren(
            alloc,
            &checkpoint.execution,
            source,
            target,
            &contains_unverified_artifacts,
        );
    }
    return contains_unverified_artifacts;
}

fn copyRecoveredCommandReplay(
    alloc: Allocator,
    source: *session_child_store.SessionChildCapability,
    target: *session_child_store.SessionChildCapability,
    replay: core_types.CommandOutputReplay,
) !bool {
    switch (replay) {
        .available => |descriptor| {
            const authenticated = recoveredCommandArtifactIsAuthenticated(
                .command_replay,
                descriptor.handle,
            );
            try copyRecoveredManagedChild(
                alloc,
                source,
                target,
                .command_replay,
                descriptor.handle,
                null,
                descriptor.framed_bytes,
            );
            var reader = command_replay_store.Reader.open(
                alloc,
                target,
                descriptor,
            ) catch |err| return recoveryArtifactReadError(err);
            defer reader.deinit();
            while (reader.nextByte() catch |err|
                return recoveryArtifactReadError(err)) |_|
            {}
            return !authenticated;
        },
        .unavailable => return false,
    }
}

fn copyRecoveredManagedChild(
    alloc: Allocator,
    source: *session_child_store.SessionChildCapability,
    target: *session_child_store.SessionChildCapability,
    contract: RecoveredArtifactContract,
    handle: []const u8,
    expected_call_id: ?[]const u8,
    expected_bytes: ?usize,
) !void {
    const kind = recoveredArtifactKind(contract);
    if (contract == .diff_content) {
        const call_id = expected_call_id orelse
            return error.SessionRecoveryBoundaryInvalid;
        if (!result_store.diffContentHandleMatchesCall(handle, call_id)) {
            return error.SessionRecoveryBoundaryInvalid;
        }
    }
    var source_file = source.openFileReadOnly(
        alloc,
        kind,
        handle,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SessionRecoveryBoundaryInvalid,
        else => return err,
    };
    defer source_file.deinit();
    const source_stat = try source_file.stat();
    if (contract == .diff_content and
        source_stat.size > result_store.diff_content_max_bytes)
    {
        return error.SessionRecoveryBoundaryInvalid;
    }
    if (expected_bytes) |expected| {
        const expected_u64 = std.math.cast(u64, expected) orelse
            return error.SessionRecoveryBoundaryInvalid;
        if (source_stat.size != expected_u64) {
            return error.SessionRecoveryBoundaryInvalid;
        }
    }
    var target_file = target.createExclusiveFile(
        alloc,
        kind,
        handle,
    ) catch |err| switch (err) {
        error.PathAlreadyExists => {
            var existing = try target.openFileReadOnly(alloc, kind, handle);
            defer existing.deinit();
            const existing_stat = try existing.stat();
            if (existing_stat.size != source_stat.size) {
                return error.SessionRecoveryBoundaryInvalid;
            }
            const source_digest = try managedFileDigest(
                &source_file,
                source_stat.size,
            );
            const existing_digest = try managedFileDigest(
                &existing,
                existing_stat.size,
            );
            if (!std.mem.eql(u8, &source_digest, &existing_digest)) {
                return error.SessionRecoveryBoundaryInvalid;
            }
            try validateRecoveredManagedChildDigest(
                contract,
                handle,
                expected_call_id,
                expected_bytes,
                source_digest,
            );
            try validateRecoveredManagedChildContent(
                alloc,
                contract,
                expected_call_id,
                target,
                handle,
            );
            return;
        },
        else => return err,
    };
    var copied = false;
    defer {
        target_file.deinit();
        if (!copied) target.delete(kind, handle) catch {};
    }

    var offset: u64 = 0;
    var buffer: [64 * 1024]u8 = undefined;
    var source_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (offset < source_stat.size) {
        const remaining = source_stat.size - offset;
        const chunk_len: usize = @intCast(@min(remaining, buffer.len));
        const read_len = source_file.readRangeInto(
            offset,
            buffer[0..chunk_len],
        ) catch |err| return recoveryArtifactReadError(err);
        if (read_len == 0) return error.SessionRecoveryBoundaryInvalid;
        source_hasher.update(buffer[0..read_len]);
        try target_file.writeAll(buffer[0..read_len]);
        offset += read_len;
    }
    try target_file.sync();
    var source_digest: [32]u8 = undefined;
    source_hasher.final(&source_digest);
    try validateRecoveredManagedChildDigest(
        contract,
        handle,
        expected_call_id,
        expected_bytes,
        source_digest,
    );
    try validateRecoveredManagedChildContent(
        alloc,
        contract,
        expected_call_id,
        target,
        handle,
    );
    var target_reader = try target.openFileReadOnly(alloc, kind, handle);
    defer target_reader.deinit();
    const target_digest = try managedFileDigest(
        &target_reader,
        source_stat.size,
    );
    if (!std.mem.eql(u8, &source_digest, &target_digest)) {
        return error.SessionChildStoreFailed;
    }
    copied = true;
}

fn managedFileDigest(
    file: *session_child_store.ManagedFile,
    size: u64,
) ![32]u8 {
    var offset: u64 = 0;
    var buffer: [64 * 1024]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (offset < size) {
        const remaining = size - offset;
        const chunk_len: usize = @intCast(@min(remaining, buffer.len));
        const read_len = file.readRangeInto(
            offset,
            buffer[0..chunk_len],
        ) catch |err| return recoveryArtifactReadError(err);
        if (read_len == 0) return error.SessionRecoveryBoundaryInvalid;
        hasher.update(buffer[0..read_len]);
        offset += read_len;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn recoveryArtifactReadError(err: anyerror) anyerror {
    return switch (err) {
        error.FileNotFound,
        error.InvalidReplayHeader,
        error.ReplaySizeMismatch,
        error.ReplayTooLarge,
        error.ReplayOffsetTooLarge,
        error.UnexpectedEndOfReplay,
        error.EndOfStream,
        error.TruncatedReplayFrame,
        error.InvalidReplayStream,
        error.EmptyReplayFrame,
        error.ReplayFrameTooLarge,
        error.Overflow,
        => error.SessionRecoveryBoundaryInvalid,
        else => err,
    };
}

fn validateRecoveredManagedChildContent(
    alloc: Allocator,
    contract: RecoveredArtifactContract,
    expected_call_id: ?[]const u8,
    target: *session_child_store.SessionChildCapability,
    handle: []const u8,
) !void {
    if (contract != .diff_content) return;
    const call_id = expected_call_id orelse
        return error.SessionRecoveryBoundaryInvalid;
    var pack = result_store.loadDiffContentManaged(
        alloc,
        target,
        call_id,
        handle,
    ) catch |err| switch (err) {
        error.InvalidResultHandle,
        error.ResultHandleNotFound,
        error.ResultTooLarge,
        error.DiffContentArtifactChanged,
        error.InvalidDiffContentArtifact,
        => return error.SessionRecoveryBoundaryInvalid,
        else => return err,
    };
    pack.deinit(alloc);
}

test "recovery rejects digest-matching handles from the wrong artifact family" {
    const alloc = std.testing.allocator;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("stored output", &digest, .{});
    const content_hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const foreign_handle = try std.fmt.allocPrint(
        alloc,
        "other-{s}.txt",
        .{&content_hex},
    );
    defer alloc.free(foreign_handle);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        validateRecoveredManagedChildDigest(
            .tool_output,
            foreign_handle,
            null,
            null,
            digest,
        ),
    );
    const foreign_replay = try std.fmt.allocPrint(
        alloc,
        "other-{s}.bin",
        .{&content_hex},
    );
    defer alloc.free(foreign_replay);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        validateRecoveredManagedChildDigest(
            .command_replay,
            foreign_replay,
            null,
            1,
            digest,
        ),
    );
    const foreign_log = try std.fmt.allocPrint(
        alloc,
        "other-{s}.log",
        .{&content_hex},
    );
    defer alloc.free(foreign_log);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        validateRecoveredManagedChildDigest(
            .command_log,
            foreign_log,
            null,
            null,
            digest,
        ),
    );
    try validateRecoveredManagedChildDigest(
        .command_replay,
        "reirin-command-replay-legacy.bin",
        null,
        1,
        digest,
    );
    try validateRecoveredManagedChildDigest(
        .command_log,
        "reirin-command-legacy.log",
        null,
        null,
        digest,
    );
    try std.testing.expect(!recoveredCommandArtifactIsAuthenticated(
        .command_replay,
        "reirin-command-replay-legacy.bin",
    ));
    try std.testing.expect(!recoveredCommandArtifactIsAuthenticated(
        .command_log,
        "reirin-command-legacy.log",
    ));
}

fn validateRecoveredManagedChildDigest(
    contract: RecoveredArtifactContract,
    handle: []const u8,
    expected_call_id: ?[]const u8,
    expected_bytes: ?usize,
    digest: [32]u8,
) !void {
    switch (contract) {
        .tool_output => {
            if (!result_store.isStoredTextHandle(handle) or
                !result_store.handleMatchesContentDigest(handle, digest))
            {
                return error.SessionRecoveryBoundaryInvalid;
            }
        },
        .tool_images => {
            if (!result_store.isImageHandle(handle) or
                !result_store.handleMatchesContentDigest(handle, digest))
            {
                return error.SessionRecoveryBoundaryInvalid;
            }
        },
        .diff_content => {
            const call_id = expected_call_id orelse
                return error.SessionRecoveryBoundaryInvalid;
            if (!result_store.diffContentHandleMatchesCall(handle, call_id) or
                !result_store.diffContentHandleMatchesContentDigest(
                    handle,
                    digest,
                ))
            {
                return error.SessionRecoveryBoundaryInvalid;
            }
        },
        .command_replay => {
            if (expected_bytes == null or
                !command_replay_store.isReplayHandle(handle) or
                (command_replay_store.hasContentDigest(handle) and
                    !command_replay_store.handleMatchesContentDigest(
                        handle,
                        digest,
                    )))
            {
                return error.SessionRecoveryBoundaryInvalid;
            }
        },
        .command_log => {
            if (expected_bytes != null or
                !isCommandLogHandle(handle) or
                (artifact_digest.hasContentDigest(handle, ".log") and
                    !artifact_digest.handleMatchesContentDigest(
                        handle,
                        ".log",
                        digest,
                    )))
            {
                return error.SessionRecoveryBoundaryInvalid;
            }
        },
    }
}

fn canonicalSnapshotLeaf(image: session.ImageAttachment, stored: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(stored)) return error.InvalidSessionFormat;
    const prefix = "images/";
    if (!std.mem.startsWith(u8, stored, prefix)) return error.InvalidSessionFormat;
    const leaf = stored[prefix.len..];
    if (leaf.len == 0 or
        std.mem.indexOfAny(u8, leaf, "/\\") != null or
        std.mem.eql(u8, leaf, ".") or
        std.mem.eql(u8, leaf, ".."))
    {
        return error.InvalidSessionFormat;
    }

    const digest = image.snapshot_sha256 orelse return error.InvalidSessionFormat;
    if (image.id == 0 or digest.len != 64) return error.InvalidSessionFormat;
    for (digest) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) {
            return error.InvalidSessionFormat;
        }
    }
    var expected_buffer: [128]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &expected_buffer,
        "image-{d}-{s}.bin",
        .{ image.id, digest[0..16] },
    ) catch return error.InvalidSessionFormat;
    if (!std.mem.eql(u8, leaf, expected)) return error.InvalidSessionFormat;
    return leaf;
}

pub fn resolveSessionSnapshotLocators(
    alloc: Allocator,
    history: []session.HistoryTurn,
    checkpoint: ?*session_codec.RecoveryCheckpoint,
    sessions_dir: []const u8,
    session_id: []const u8,
) !void {
    const session_dir = try sessionDirPath(alloc, sessions_dir, session_id);
    defer mem_utils.free(alloc, session_dir);
    const image_dir = try std.fs.path.join(alloc, &.{ session_dir, "images" });
    defer mem_utils.free(alloc, image_dir);

    for (history) |*turn| {
        const images = switch (turn.*) {
            .compacted_summary => |*entry| {
                try resolveCheckpointFrames(alloc, entry, image_dir);
                continue;
            },
            .assistant => |*entry| entry.user.images,
            .interrupted => |*entry| entry.user.images,
        };
        try resolveImageSnapshotLocators(alloc, images, image_dir);
    }
    if (checkpoint) |value| try resolveImageSnapshotLocators(alloc, value.user.images, image_dir);
}

/// Resolves snapcompact frame locators and verifies every page's digest. A
/// missing, malformed or corrupt page drops the whole archive (a partial one
/// would misstate reading order) and appends a note to the handoff instead of
/// failing the resume.
fn resolveCheckpointFrames(
    alloc: Allocator,
    entry: *core_types.CompactedSummaryHistoryTurn,
    image_dir: []const u8,
) !void {
    if (entry.frames.len == 0) return;
    const failure: ?anyerror = for (entry.frames) |*frame| {
        const stored = frame.snapshot_path orelse break error.MissingImageSnapshot;
        const leaf = canonicalSnapshotLeaf(frame.*, stored) catch |err| break err;
        const resolved = try std.fs.path.join(alloc, &.{ image_dir, leaf });
        mem_utils.free(alloc, stored);
        frame.snapshot_path = resolved;
        var verified = image_attachments.loadVerifiedSnapshot(alloc, frame.*, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break err,
        };
        verified.deinit(alloc);
    } else null;
    const err = failure orelse return;
    telemetry.event(.warn, "session", "snapcompact_frames_unavailable", .{}, "frames={d} err={s}; dropping archive pages", .{ entry.frames.len, @errorName(err) });
    const noted = try std.mem.concat(alloc, u8, &.{ entry.summary, core_types.snapcompact_frames_unavailable_note });
    mem_utils.free(alloc, entry.summary);
    entry.summary = noted;
    core_types.freeImageAttachmentSlice(alloc, entry.frames);
    entry.frames = &.{};
}

fn resolveImageSnapshotLocators(
    alloc: Allocator,
    images: []session.ImageAttachment,
    image_dir: []const u8,
) !void {
    for (images) |*image| {
        const stored = image.snapshot_path orelse continue;
        const leaf = try canonicalSnapshotLeaf(image.*, stored);
        const resolved = try std.fs.path.join(alloc, &.{ image_dir, leaf });
        mem_utils.free(alloc, stored);
        image.snapshot_path = resolved;
    }
}

test "session snapshot locators resolve through their owning store" {
    const alloc = std.testing.allocator;
    var history = try alloc.alloc(session.HistoryTurn, 1);
    errdefer alloc.free(history);
    history[0] = try session.makeAssistantTurn(alloc, "images", "done");
    defer session.freeHistoryTurnSlice(alloc, history);
    history[0].assistant.user.images = try session.dupeImageAttachmentSlice(alloc, &.{
        .{
            .id = 1,
            .path = @constCast("/tmp/source-a.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast("images/image-1-aaaaaaaaaaaaaaaa.bin"),
            .snapshot_sha256 = @constCast("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        },
        .{
            .id = 2,
            .path = @constCast("/tmp/source-b.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast("images/image-2-bbbbbbbbbbbbbbbb.bin"),
            .snapshot_sha256 = @constCast("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
        },
        .{
            .id = 3,
            .path = @constCast("/tmp/legacy-path-only.png"),
            .media_type = @constCast("image/png"),
        },
    });

    try resolveSessionSnapshotLocators(
        alloc,
        history,
        null,
        "/new/reirin-home/sessions",
        "id",
    );

    try std.testing.expectEqualStrings(
        "/new/reirin-home/sessions/id/images/image-1-aaaaaaaaaaaaaaaa.bin",
        history[0].assistant.user.images[0].snapshot_path.?,
    );
    try std.testing.expectEqualStrings(
        "/new/reirin-home/sessions/id/images/image-2-bbbbbbbbbbbbbbbb.bin",
        history[0].assistant.user.images[1].snapshot_path.?,
    );
    try std.testing.expect(history[0].assistant.user.images[2].snapshot_path == null);
}

test "session snapshot locator resolver rejects noncanonical tampering" {
    const alloc = std.testing.allocator;
    const tampered = [_][]const u8{
        "",
        "images/",
        "images/.",
        "images/..",
        "images/../image-1-aaaaaaaaaaaaaaaa.bin",
        "images/nested/image-1-aaaaaaaaaaaaaaaa.bin",
        "images//image-1-aaaaaaaaaaaaaaaa.bin",
        "other/image-1-aaaaaaaaaaaaaaaa.bin",
        "/tmp/image-1-aaaaaaaaaaaaaaaa.bin",
        "images/image-2-aaaaaaaaaaaaaaaa.bin",
        "images/image-1-bbbbbbbbbbbbbbbb.bin",
        "images/image-1-aaaaaaaaaaaaaaaa.png",
    };

    for (tampered) |locator| {
        var history = try alloc.alloc(session.HistoryTurn, 1);
        history[0] = try session.makeAssistantTurn(alloc, "images", "done");
        defer session.freeHistoryTurnSlice(alloc, history);
        history[0].assistant.user.images = try session.dupeImageAttachmentSlice(alloc, &.{.{
            .id = 1,
            .path = @constCast("/tmp/source.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast(locator),
            .snapshot_sha256 = @constCast("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        }});
        try std.testing.expectError(
            error.InvalidSessionFormat,
            resolveSessionSnapshotLocators(
                alloc,
                history,
                null,
                "/new/reirin-home/sessions",
                "id",
            ),
        );
    }
}

test "session snapshot locator resolver rejects symlink leaves and directories" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const image_bytes = "\x89PNG\r\n\x1a\noutside";
    var digest_bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image_bytes, &digest_bytes, .{});
    const digest = std.fmt.bytesToHex(digest_bytes, .lower);
    var canonical_leaf_buffer: [64]u8 = undefined;
    const canonical_leaf = try std.fmt.bufPrint(
        &canonical_leaf_buffer,
        "image-1-{s}.bin",
        .{digest[0..16]},
    );
    var locator_buffer: [80]u8 = undefined;
    const locator = try std.fmt.bufPrint(
        &locator_buffer,
        "images/{s}",
        .{canonical_leaf},
    );

    for ([_]bool{ false, true }) |symlink_directory| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const sessions_name = if (symlink_directory)
            "sessions-symlink-dir"
        else
            "sessions-symlink-leaf";
        try tmp.dir.createDir(
            std.testing.io,
            sessions_name,
            io_mod.private_dir_permissions,
        );
        var sessions = try tmp.dir.openDir(std.testing.io, sessions_name, .{});
        defer sessions.close(std.testing.io);
        try sessions.createDir(
            std.testing.io,
            "session",
            io_mod.private_dir_permissions,
        );
        var session_dir = try sessions.openDir(std.testing.io, "session", .{});
        defer session_dir.close(std.testing.io);

        if (symlink_directory) {
            try tmp.dir.createDir(
                std.testing.io,
                "outside-images",
                io_mod.private_dir_permissions,
            );
            var outside_images = try tmp.dir.openDir(std.testing.io, "outside-images", .{});
            defer outside_images.close(std.testing.io);
            {
                var file = try outside_images.createFile(
                    std.testing.io,
                    canonical_leaf,
                    .{},
                );
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, image_bytes);
            }
            const outside_images_path = try io_mod.dirRealpathAlloc(
                alloc,
                tmp.dir,
                "outside-images",
            );
            defer alloc.free(outside_images_path);
            session_dir.symLink(
                std.testing.io,
                outside_images_path,
                "images",
                .{ .is_directory = true },
            ) catch |err| switch (err) {
                error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
                else => return err,
            };
        } else {
            try session_dir.createDir(
                std.testing.io,
                "images",
                io_mod.private_dir_permissions,
            );
            var images_dir = try session_dir.openDir(std.testing.io, "images", .{});
            defer images_dir.close(std.testing.io);
            const outside_name = "outside.bin";
            {
                var file = try tmp.dir.createFile(std.testing.io, outside_name, .{});
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, image_bytes);
            }
            const outside_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, outside_name);
            defer alloc.free(outside_path);
            images_dir.symLink(
                std.testing.io,
                outside_path,
                canonical_leaf,
                .{ .is_directory = false },
            ) catch |err| switch (err) {
                error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
                else => return err,
            };
        }

        const sessions_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, sessions_name);
        defer alloc.free(sessions_path);
        var history = try alloc.alloc(session.HistoryTurn, 1);
        history[0] = try session.makeAssistantTurn(alloc, "images", "done");
        defer session.freeHistoryTurnSlice(alloc, history);
        history[0].assistant.user.images = try session.dupeImageAttachmentSlice(alloc, &.{.{
            .id = 1,
            .path = @constCast("source.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast(locator),
            .snapshot_sha256 = @constCast(digest[0..]),
        }});

        try resolveSessionSnapshotLocators(
            alloc,
            history,
            null,
            sessions_path,
            "session",
        );
        try std.testing.expectError(
            error.ImageSnapshotPathUnsafe,
            image_attachments.loadVerifiedSnapshot(
                alloc,
                history[0].assistant.user.images[0],
                .{},
            ),
        );
    }
}

pub fn isPristineStartedSession(loaded: *const LoadedWritableSession) bool {
    return loaded.freshly_started and
        std.mem.eql(u8, loaded.active_id, loaded.state.id) and
        std.mem.eql(u8, loaded.log.session_id, loaded.state.id) and
        loaded.state.history.len == 0 and
        loaded.state.context_history_start == 0 and
        loaded.state.total_input_tokens == 0 and
        loaded.state.total_output_tokens == 0 and
        loaded.state.recovery_checkpoint == null and
        !(hasDurableDreamSidecar(loaded.log.dir.dir) catch |err| {
            // An unreadable sidecar is not proof of an empty session. Never
            // erase a saved report because its retention hook could not run.
            telemetry.event(.warn, "session", "pristine_dream_sidecar_unverified", .{}, "session={s} err={s}", .{ loaded.active_id, @errorName(err) });
            return false;
        }) and
        !(hasDurableComicArtifacts(loaded.log.dir.dir, null) catch |err| {
            // Even a page saved before record publication is user work. An
            // unreadable run must not turn failed retention into data loss.
            telemetry.event(.warn, "session", "pristine_comic_sidecar_unverified", .{}, "session={s} err={s}", .{ loaded.active_id, @errorName(err) });
            return false;
        });
}

fn hasDurableDreamSidecar(session_dir: std.Io.Dir) !bool {
    var dream = session_dir.openDir(io_mod.getIo(), "dream", .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dream.close(io_mod.getIo());
    const stat = dream.statFile(io_mod.getIo(), "run.json", .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.SessionPathUnsafe;
    return true;
}

fn hasDurableComicArtifacts(session_dir: std.Io.Dir, run_id: ?[]const u8) !bool {
    var comic = (try openComicArtifactDirectory(session_dir, "comic")) orelse return false;
    defer comic.close(io_mod.getIo());
    if (run_id) |id| {
        var run = (try openComicArtifactDirectory(comic, id)) orelse return false;
        defer run.close(io_mod.getIo());
        return comicRunHasDurableArtifact(run);
    }
    var iterator = comic.iterate();
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
        validateSessionId(entry.name) catch continue;
        var run = (try openComicArtifactDirectory(comic, entry.name)) orelse continue;
        defer run.close(io_mod.getIo());
        if (try comicRunHasDurableArtifact(run)) return true;
    }
    return false;
}

fn openComicArtifactDirectory(parent: std.Io.Dir, name: []const u8) !?std.Io.Dir {
    const dir = parent.openDir(io_mod.getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.SessionPathUnsafe,
        else => return err,
    };
    return dir;
}

fn comicRunHasDurableArtifact(run: std.Io.Dir) !bool {
    var iterator = run.iterate();
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (!std.mem.eql(u8, entry.name, "record.json") and !isComicPageFilename(entry.name)) continue;
        const stat = run.statFile(io_mod.getIo(), entry.name, .{
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind != .file or stat.nlink != 1) return error.SessionPathUnsafe;
        return true;
    }
    return false;
}

fn isComicPageFilename(name: []const u8) bool {
    const prefix = "page-";
    const suffix = ".png";
    if (name.len <= prefix.len + suffix.len or
        !std.mem.startsWith(u8, name, prefix) or
        !std.mem.endsWith(u8, name, suffix)) return false;
    const index = name[prefix.len .. name.len - suffix.len];
    if (index[0] == '0') return false;
    for (index) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn loadedWriterBelongsToStore(
    store: Store,
    alloc: Allocator,
    loaded: *const LoadedWritableSession,
) !bool {
    return loadedWriterBelongsToRoot(
        alloc,
        loaded,
        store.sessions_dir,
    );
}

fn loadedWriterBelongsToRoot(
    alloc: Allocator,
    loaded: *const LoadedWritableSession,
    root_path: []const u8,
) !bool {
    const actual_path = try io_mod.dirRealpathAlloc(
        alloc,
        loaded.log.dir.dir,
        "",
    );
    defer mem_utils.free(alloc, actual_path);
    const expected_path = try sessionDirPath(
        alloc,
        root_path,
        loaded.active_id,
    );
    defer mem_utils.free(alloc, expected_path);
    return std.mem.eql(u8, expected_path, actual_path);
}

fn prepareWritableSessionDir(dir: std.Io.Dir) !void {
    const permissions = io_mod.private_dir_permissions;
    dir.setPermissions(io_mod.getIo(), permissions) catch
        return error.PrivateStatePermissionsUnsupported;
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.SessionPathUnsafe;
    if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn initWithHome(alloc: Allocator, home: []const u8, workspace_root: []const u8, ensure_layout: bool) !Store {
    const trimmed_workspace = normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;

    var canonical_root = session_log.Root.initFromHome(
        alloc,
        home,
        if (ensure_layout) .writable else .read_only,
    ) catch |err| switch (err) {
        error.OutOfMemory,
        error.PrivateStatePermissionsUnsupported,
        error.SessionPathUnsafe,
        => return err,
        else => {
            if (!ensure_layout) return err;
            telemetry.event(.err, "session", "writable_layout_failed", .{}, "source_error={s} mapped_error=DurableLayoutFailed", .{@errorName(err)});
            return error.DurableLayoutFailed;
        },
    };
    errdefer canonical_root.deinit(alloc);
    const sessions_dir = try mem_utils.dupe(alloc, canonical_root.display_root);
    errdefer mem_utils.free(alloc, sessions_dir);
    const home_dir = try mem_utils.dupe(alloc, home);
    errdefer mem_utils.free(alloc, home_dir);
    const owned_workspace = try mem_utils.dupe(alloc, trimmed_workspace);
    errdefer mem_utils.free(alloc, owned_workspace);
    return .{
        .sessions_dir = sessions_dir,
        .home_dir = home_dir,
        .workspace_root = owned_workspace,
        .canonical_root = canonical_root,
    };
}
fn parseRememberedSessionId(bytes: []const u8) ![]const u8 {
    if (bytes.len < 2 or bytes.len > 256 or bytes[bytes.len - 1] != '\n') return error.InvalidRememberedSession;
    const id = bytes[0 .. bytes.len - 1];
    validateSessionId(id) catch return error.InvalidRememberedSession;
    return id;
}

const TempStore = struct {
    home: []u8,
    workspace: []u8,
    store: Store,

    fn deinit(self: *TempStore, alloc: Allocator) void {
        self.store.deinit(alloc);
        mem_utils.free(alloc, self.workspace);
        mem_utils.free(alloc, self.home);
    }
};

fn initTempStore(alloc: Allocator, tmp: *std.testing.TmpDir) !TempStore {
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    errdefer mem_utils.free(alloc, home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    errdefer mem_utils.free(alloc, workspace);
    var store = try Store.initFromHome(alloc, home, workspace);
    errdefer store.deinit(alloc);
    return .{ .home = home, .workspace = workspace, .store = store };
}

fn testDurableState(
    alloc: Allocator,
    id: []const u8,
    workspace_root: []const u8,
) !session_codec.DurableSessionState {
    return .{
        .id = try mem_utils.dupe(alloc, id),
        .origin_workspace_root = try mem_utils.dupe(alloc, workspace_root),
        .workspace_root = try mem_utils.dupe(alloc, workspace_root),
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = try mem_utils.dupe(alloc, "test/model"),
            .effort = core_types.ReasoningEffort.literal("high"),
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

fn makeSessionDir(alloc: Allocator, store: Store, id: []const u8) !void {
    const dir = try sessionDirPath(alloc, store.sessions_dir, id);
    defer mem_utils.free(alloc, dir);
    try config_runtime.makeAbsolutePath(dir);
}

fn sessionTreeAppend(alloc: Allocator, writer: *LoadedWritableSession, user: []const u8, assistant: []const u8) !void {
    const turn = try session.makeAssistantTurn(alloc, user, assistant);
    defer session.freeHistoryTurn(alloc, turn);
    _ = try writer.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = session.ConversationLanguage.literal("en"),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .turn = turn,
    } }, 20);
}

test "session tree overlapping preparations cannot replace an unpublished projection" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "single-preparation", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "A", "answer A");
    try sessionTreeAppend(alloc, &writer, "B", "answer B");
    var prepared = try writer.prepareTreeNavigation(alloc, 2);
    var prepared_owned = true;
    defer if (prepared_owned) prepared.deinit(alloc);
    if (writer.prepareTreeNavigation(alloc, 5)) |second| {
        var unexpected = second;
        unexpected.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.SessionTreeBusy, err);
    try std.testing.expectError(error.SessionTreeBusy, writer.setTreeLabel(alloc, 2, "must wait"));
    var selected = try writer.commitTreeNavigation(alloc, &prepared);
    defer selected.deinit(alloc);
    var saved = try ctx.store.loadReadOnly(alloc, initial.id);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), saved.history.len);
    try std.testing.expectEqualStrings("A", saved.history[0].assistant.user.text);
    try writer.setTreeLabel(alloc, 2, "allowed after commit");
    {
        var cancelled = try writer.prepareTreeNavigation(alloc, 5);
        defer cancelled.deinit(alloc);
        // Releasing an older, committed object must not release a newer guard.
        prepared.deinit(alloc);
        prepared_owned = false;
        try std.testing.expectError(error.SessionTreeBusy, writer.requireWritable());
    }
    try writer.requireWritable();
    try writer.setTreeLabel(alloc, 2, "allowed after cancellation");
}

test "session tree injected locator allocation failure leaves head writer and context unchanged" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const Hook = struct {
        failing: *std.testing.FailingAllocator,
        boundary: TestBoundary,

        fn arm(raw: ?*anyopaque, point: TestBoundary) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (point != self.boundary) return;
            self.failing.fail_index = self.failing.alloc_index;
            self.failing.resize_fail_index = self.failing.resize_index;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "prepare-navigation", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "A", "answer A");
    try sessionTreeAppend(alloc, &writer, "B", "answer B");
    var installed = try ctx.store.navigateTree(alloc, &writer, 5);
    defer installed.deinit(alloc);
    const before_revision = (try session_tree.revision(&writer.log.dir)).?;
    const before_bytes = try writer.conversation_writer.readAllForTest(alloc);
    defer alloc.free(before_bytes);
    // Both historical context selection and a user/editor selection must fail
    // before publication when the resolver's first real allocation is refused.
    for ([_]u64{ 2, 4 }) |target| {
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        var store = ctx.store;
        var hook = Hook{ .failing = &failing, .boundary = if (target == 2) .navigation_prepared else .navigation_editor_resolving };
        store.test_hooks = .{ .context = &hook, .callback = Hook.arm };
        try std.testing.expectError(error.OutOfMemory, store.navigateTree(failing.allocator(), &writer, target));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(before_revision, (try session_tree.revision(&writer.log.dir)).?);
        try std.testing.expectEqualStrings("B", writer.state.history[1].assistant.user.text);
        try std.testing.expect(writer.conversation_writer.failure == null);
        const after_bytes = try writer.conversation_writer.readAllForTest(alloc);
        defer alloc.free(after_bytes);
        try std.testing.expectEqualStrings(before_bytes, after_bytes);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    var selected = try ctx.store.loadReadOnly(alloc, initial.id);
    defer selected.deinit(alloc);
    try std.testing.expectEqualStrings("B", selected.history[1].assistant.user.text);
}

test "session tree paging rejects publication during classification before binding counts" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const Hook = struct {
        store: Store,
        writer: *LoadedWritableSession,
        boundary: TestBoundary,
        fired: bool = false,

        fn publish(raw: ?*anyopaque, point: TestBoundary) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (point != self.boundary or self.fired) return;
            self.fired = true;
            var result = try self.store.navigateTree(std.testing.allocator, self.writer, 5);
            defer result.deinit(std.testing.allocator);
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "paging-race", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "A", "answer A");
    try sessionTreeAppend(alloc, &writer, "B", "a much longer answer B");
    for ([_]TestBoundary{ .history_revision_sampled, .history_classified }) |boundary| {
        var selected = try ctx.store.navigateTree(alloc, &writer, 2);
        defer selected.deinit(alloc);
        var hook = Hook{ .store = ctx.store, .writer = &writer, .boundary = boundary };
        var store = ctx.store;
        store.test_hooks = .{ .context = &hook, .callback = Hook.publish };
        try std.testing.expectError(error.StaleHistoryPageCursor, store.loadHistoryPage(alloc, initial.id, null, 1));
        try std.testing.expect(hook.fired);
        var page = try ctx.store.loadHistoryPage(alloc, initial.id, null, 1);
        defer page.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), page.history_len);
        try std.testing.expectEqualStrings("B", page.turns[0].assistant.user.text);
    }
}

test "session tree reclamation bounds retained bytes while preserving siblings and pinned readers" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "bounded-tree", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "A", "original A");
    try writer.setTreeLabel(alloc, 2, "original");
    const pinned = try session_tree.pin_events(&writer.log.dir, .read_only);
    defer pinned.file.close(std.testing.io);
    const expected_old = try writer.conversation_writer.readAllForTest(alloc);
    defer alloc.free(expected_old);
    const payload = try alloc.alloc(u8, 10 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const turns = 64;
    for (0..turns) |_| try sessionTreeAppend(alloc, &writer, "new turn", payload);
    var scan = try writer.log.dir.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer scan.close(std.testing.io);
    var entries = scan.iterate();
    var count: usize = 0;
    var bytes: u64 = 0;
    while (try entries.next(std.testing.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "tree-") or std.mem.eql(u8, entry.name, "tree-head")) continue;
        count += 1;
        bytes += (try scan.statFile(std.testing.io, entry.name, .{ .follow_symlinks = false })).size;
    }
    try std.testing.expectEqual(@as(usize, 4), count); // two graph/log pairs
    try std.testing.expect(bytes < 5 * (turns + 1) * payload.len);
    try std.testing.expectEqual(@as(u64, 0), (try pinned.file.stat(std.testing.io)).nlink);
    var old_file = pinned.file;
    const actual_old = try io_mod.readFileToEnd(alloc, &old_file, 64 * 1024);
    defer alloc.free(actual_old);
    try std.testing.expectEqualStrings(expected_old, actual_old);
    var selected = try ctx.store.navigateTree(alloc, &writer, 2);
    defer selected.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "alternative", "answer alternative");
    var graph = try ctx.store.treeSnapshot(alloc, initial.id);
    defer graph.deinit();
    try std.testing.expectEqual(@as(usize, (turns + 2) * 3), graph.entries.len);
    try std.testing.expectEqualStrings("new turn", graph.entries[3].text);
    try std.testing.expectEqual(@as(u64, 2), graph.entries[graph.entries.len - 3].parent_id);
}

test "session tree linear log import navigation siblings labels checkpoints and restart" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "branching", ctx.workspace);
    defer initial.deinit(alloc);
    {
        var writer = try ctx.store.startWritableSession(alloc, initial);
        defer writer.deinit(alloc);
        try sessionTreeAppend(alloc, &writer, "A", "answer A");
        try sessionTreeAppend(alloc, &writer, "B", "answer B");
        var before = try ctx.store.treeSnapshot(alloc, initial.id);
        defer before.deinit();
        try std.testing.expectEqual(@as(usize, 6), before.entries.len);
        try std.testing.expectEqual(@as(u64, 0), before.revision);
        try writer.setTreeLabel(alloc, 2, "alternative root");
        var stale = try session_tree.Tree.load(alloc, &writer.log.dir);
        defer stale.deinit();
        try writer.associateTreeCheckpoint(alloc, 0, "workspace-root-checkpoint");
        try std.testing.expectError(error.SessionTreeRevisionConflict, stale.publish(alloc, &writer.log.dir));
        try std.testing.expectError(error.SessionTreeCheckpointAlreadyAssociated, writer.associateTreeCheckpoint(alloc, 0, "different-checkpoint"));
        try writer.associateTreeCheckpoint(alloc, 2, "workspace-A-checkpoint");
        try writer.associateTreeCheckpoint(alloc, 3, "workspace-after-A");
        try writer.associateTreeBeforeCheckpoint(alloc, 1, "workspace-before-A");
        try std.testing.expectError(error.SessionTreeCheckpointTargetInvalid, writer.associateTreeBeforeCheckpoint(alloc, 2, "workspace-before-A"));
        try std.testing.expectError(error.SessionTreeCheckpointAlreadyAssociated, writer.associateTreeBeforeCheckpoint(alloc, 1, "other"));
        var selection = try ctx.store.navigateTree(alloc, &writer, 2);
        defer selection.deinit(alloc);
        try std.testing.expectEqualStrings("workspace-A-checkpoint", selection.checkpoint.?);
        try std.testing.expect(selection.editor_user == null);
        try std.testing.expectEqual(@as(usize, 1), writer.state.history.len);
        try std.testing.expectEqualStrings("answer A", writer.state.history[0].assistant.assistant);
        try std.testing.expect(writer.state.recovery_checkpoint == null);
        try sessionTreeAppend(alloc, &writer, "C", "answer C");
        var branches = try ctx.store.treeSnapshot(alloc, initial.id);
        defer branches.deinit();
        try std.testing.expectEqual(@as(usize, 9), branches.entries.len);
        try std.testing.expectEqual(@as(u64, 2), branches.entries[6].parent_id);
        try std.testing.expectEqualStrings("B", branches.entries[3].text);
        try std.testing.expectEqualStrings("alternative root", branches.entries[1].label.?);
        var selected = try ctx.store.loadReadOnly(alloc, initial.id);
        defer selected.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), selected.history.len);
        try std.testing.expectEqualStrings("C", selected.history[1].assistant.user.text);
        var archive = try ctx.store.loadReadOnlyDetail(alloc, initial.id, .{});
        defer archive.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), archive.state.history.len);
        try std.testing.expectEqualStrings("C", archive.state.history[1].assistant.user.text);
    }
    var resumed = try ctx.store.resumeForWrite(alloc, initial.id);
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("C", resumed.state.history[1].assistant.user.text);
    var old_branch = try ctx.store.navigateTree(alloc, &resumed, 5);
    defer old_branch.deinit(alloc);
    try std.testing.expectEqualStrings("answer B", resumed.state.history[1].assistant.assistant);
    var root = try ctx.store.navigateTree(alloc, &resumed, 1);
    defer root.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 0), root.selected);
    try std.testing.expectEqualStrings("A", root.editor_user.?.text);
    // A user entry restores its own before bytes, never the root/parent after bytes.
    try std.testing.expectEqualStrings("workspace-before-A", root.checkpoint.?);
    try std.testing.expectEqual(@as(usize, 0), resumed.state.history.len);
    var second_user = try ctx.store.navigateTree(alloc, &resumed, 4);
    defer second_user.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), second_user.selected);
    try std.testing.expect(second_user.checkpoint == null);
    try std.testing.expectError(error.SessionTreeNodeNotFound, ctx.store.navigateTree(alloc, &resumed, 1000));
}

test "session tree conversation-only selection never attaches present-day bytes to historical A" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    // Oracle gate 1: A writes files A, B writes files B, the user selects A
    // without restoring and continues. The capture that follows must bind the
    // present-day (B) bytes only to the new user entry, never to A's nodes, so a
    // later restore of A still yields A's bytes (or is unavailable).
    const provenance = @import("session_checkpoint_provenance.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "historical-capture", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    const Turn = struct {
        fn run(c: anytype, w: *LoadedWritableSession, state: *provenance.State, user: []const u8, before: []const u8, after: []const u8) !void {
            var graph = try c.store.treeSnapshot(alloc, w.active_id);
            defer graph.deinit();
            try state.begin(alloc, w.active_id, graph.selected, graph.entries.len);
            try state.set_before_reference(alloc, before);
            try sessionTreeAppend(alloc, w, user, "answer");
            var done = try c.store.treeSnapshot(alloc, w.active_id);
            defer done.deinit();
            const binding = (try state.resolve(w.active_id, done.entries, done.selected)).?;
            try w.associateTreeBeforeCheckpoint(alloc, binding.user_id, state.before_reference.?);
            try w.associateTreeCheckpoint(alloc, binding.after_id, after);
            state.deinit(alloc);
        }
    };
    var state: provenance.State = .{};
    defer state.deinit(alloc);
    try Turn.run(&ctx, &writer, &state, "A", "files-empty", "files-A");
    try Turn.run(&ctx, &writer, &state, "B", "files-A", "files-B");
    var moved = try ctx.store.navigateTree(alloc, &writer, 2); // A's assistant, no restore
    defer moved.deinit(alloc);
    try std.testing.expect(moved.checkpoint == null);
    try Turn.run(&ctx, &writer, &state, "C", "files-B", "files-C");
    var graph = try ctx.store.treeSnapshot(alloc, initial.id);
    defer graph.deinit();
    try std.testing.expectEqual(@as(usize, 9), graph.entries.len);
    try std.testing.expectEqualStrings("files-empty", graph.entries[0].before_checkpoint.?);
    try std.testing.expect(graph.entries[1].checkpoint == null);
    try std.testing.expectEqualStrings("files-A", graph.entries[2].checkpoint.?);
    try std.testing.expectEqual(@as(u64, 2), graph.entries[6].parent_id);
    try std.testing.expectEqualStrings("files-B", graph.entries[6].before_checkpoint.?);
    try std.testing.expectEqualStrings("files-C", graph.entries[8].checkpoint.?);
    for (graph.entries[0..6]) |entry| {
        if (entry.checkpoint) |value| try std.testing.expect(!std.mem.eql(u8, value, "files-B") or entry.id == 6);
        if (entry.before_checkpoint) |value| try std.testing.expect(!std.mem.eql(u8, value, "files-B"));
    }
    var restore_a = try ctx.store.navigateTree(alloc, &writer, 3);
    defer restore_a.deinit(alloc);
    try std.testing.expectEqualStrings("files-A", restore_a.checkpoint.?);
    var retry_a = try ctx.store.navigateTree(alloc, &writer, 1);
    defer retry_a.deinit(alloc);
    try std.testing.expectEqualStrings("files-empty", retry_a.checkpoint.?);
}

test "session fork retains selected transcript and artifacts after source deletion without live authority" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "fork-source", ctx.workspace);
    defer initial.deinit(alloc);
    var source = try ctx.store.startWritableSession(alloc, initial);
    var source_owned = true;
    defer if (source_owned) source.deinit(alloc);
    try sessionTreeAppend(alloc, &source, "A", "answer A");
    try sessionTreeAppend(alloc, &source, "B", "answer B");
    const handle = try result_store.storeLargeResultManaged(alloc, try source.childCapability(), "call", "read_file", "artifact survives source deletion\x00\xff");
    defer alloc.free(handle);
    var rules = [_]session_permission_state.Rule{.{
        .id = .{ .value = 1 },
        .key = try session_permission_state.RuleKey.init(.command, "test-command"),
        .display_identity = @constCast("test-command"),
        .decision = .allow,
        .generation = 1,
    }};
    try source.replacePermissionState(alloc, .{ .next_generation = 2, .rules = std.ArrayList(session_permission_state.Rule).fromOwnedSlice(&rules) }, 20);
    try io_mod.durableReplaceVerified(alloc, &source.log.dir, "recovery.asked", "source-only-marker");
    var fork = try ctx.store.forkSession(alloc, &source, 4);
    defer fork.deinit(alloc);
    try std.testing.expectEqualStrings("B", fork.navigation.editor_user.?.text);
    try std.testing.expect(!std.mem.eql(u8, source.active_id, fork.writable.active_id));
    try std.testing.expectEqual(@as(usize, 1), fork.writable.state.history.len);
    try std.testing.expectEqualStrings("answer A", fork.writable.state.history[0].assistant.assistant);
    try std.testing.expect(fork.writable.state.recovery_checkpoint == null);
    try std.testing.expect(fork.writable.state.last_subagent_work_id == null);
    try std.testing.expect(!fork.writable.state.subagent_child);
    try std.testing.expectEqual(@as(usize, 0), fork.writable.state.permission_state.rules.items.len);
    try std.testing.expectError(error.FileNotFound, fork.writable.log.dir.dir.openFile(std.testing.io, "recovery.asked", .{}));
    try std.testing.expectEqual(PristineDiscardDisposition.discarded, ctx.store.deleteCommittedSession(alloc, &source));
    source_owned = false;
    var artifact = try (try fork.writable.childCapability()).openFileReadOnly(alloc, .tool_results, handle);
    defer artifact.deinit();
    const copied = try artifact.readToEnd(alloc, 1024);
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("artifact survives source deletion\x00\xff", copied);
    try sessionTreeAppend(alloc, &fork.writable, "independent", "fork reply");
    var restored = try ctx.store.loadReadOnly(alloc, fork.writable.active_id);
    defer restored.deinit(alloc);
    try std.testing.expectEqualStrings("independent", restored.history[1].assistant.user.text);
}

test "session tree arbitrary tool entry selection yields paired results without recovery" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "partial-tree", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    const handle = try result_store.storeLargeResultManaged(alloc, try writer.childCapability(), "a", "read_file", "actual result");
    defer alloc.free(handle);
    const events = [_]session_event.ConversationEvent{
        .{ .user = .{ .text = "inspect" } },
        .{ .assistant = .{ .text = "checking" } },
        .{ .tool_call = .{ .call_id = "a", .tool_name = "read_file", .arguments_json = "{}" } },
        .{ .tool_call = .{ .call_id = "b", .tool_name = "read_file", .arguments_json = "{}" } },
        .{ .tool_result = .{ .call_id = "a", .tool_name = "read_file", .status = .success, .artifact_ref = handle, .stored_bytes = 13, .output_bytes = 13, .completeness = .complete, .preview = "actual result" } },
        .{ .tool_result = .{ .call_id = "b", .tool_name = "read_file", .status = .success, .artifact_ref = handle, .stored_bytes = 13, .output_bytes = 13, .completeness = .complete, .preview = "actual result" } },
        .{ .assistant = .{ .text = "finished" } },
        .{ .turn_completed = .{} },
    };
    for (events) |event| _ = try writer.conversation_writer.append(alloc, 20, event);
    for ([_]u64{ 2, 3, 4, 5, 6, 7, 8 }) |target| {
        var selection = try ctx.store.navigateTree(alloc, &writer, target);
        defer selection.deinit(alloc);
        try std.testing.expectEqual(target, selection.selected);
        try std.testing.expect(writer.state.recovery_checkpoint == null);
        try std.testing.expect(!writer.conversation_writer.turn_open);
        try std.testing.expectEqual(@as(usize, 1), writer.state.history.len);
        const turn = writer.state.history[0].assistant;
        for (turn.execution.tool_steps) |step| try std.testing.expectEqual(step.tool_calls.len, step.tool_results.len);
        if (target == 5) {
            const outputs = turn.execution.tool_steps[0].tool_results;
            try std.testing.expectEqual(@as(usize, 2), outputs.len);
            try std.testing.expectEqualStrings("actual result", outputs[0].output);
            try std.testing.expectEqual(core_types.PersistedToolStatus.failure, outputs[1].status);
            try std.testing.expect(std.mem.indexOf(u8, outputs[1].output, "not executed by navigation") != null);
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var messages: std.ArrayList(core_types.ChatMessage) = .empty;
        try session.appendActiveContextHistoryChatMessages(arena.allocator(), &messages, writer.state.history, 0);
        try std.testing.expect(messages.items.len > 0);
    }
    var snapshot = try ctx.store.treeSnapshot(alloc, initial.id);
    defer snapshot.deinit();
    try std.testing.expectEqual(events.len, snapshot.entries.len);
}

test "session tree compaction after partial navigation and history cursors bind selected branch" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "compact-tree", ctx.workspace);
    defer initial.deinit(alloc);
    {
        var writer = try ctx.store.startWritableSession(alloc, initial);
        defer writer.deinit(alloc);
        try sessionTreeAppend(alloc, &writer, "A", "answer A");
        try sessionTreeAppend(alloc, &writer, "B", "answer B");
        try writer.setTreeLabel(alloc, 2, "A");
        var page = try ctx.store.loadHistoryPage(alloc, initial.id, null, 1);
        defer page.deinit(alloc);
        // Even malformed stale recovery data must not be consulted after a
        // historical selection; it must never arm a former recovery request.
        try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "recovery.json", "stale recovery must be removed");
        var selection = try ctx.store.navigateTree(alloc, &writer, 2);
        defer selection.deinit(alloc);
        try std.testing.expectError(error.StaleHistoryPageCursor, ctx.store.loadHistoryPage(alloc, initial.id, page.next_cursor, 1));
        _ = try writer.commitContextCompaction(alloc, .{ .summary = @constCast("A summarized"), .removed_turn_count = 1, .compaction_count = 1 }, null, null, 30);
        try sessionTreeAppend(alloc, &writer, "C", "answer C");
    }
    var restored = try ctx.store.resumeForWrite(alloc, initial.id);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.state.recovery_checkpoint == null);
    try std.testing.expectEqual(@as(usize, 2), restored.state.history.len);
    try std.testing.expectEqualStrings("A summarized", restored.state.history[0].compacted_summary.summary);
    try std.testing.expectEqualStrings("C", restored.state.history[1].assistant.user.text);
    var detail = try ctx.store.loadReadOnlyDetail(alloc, initial.id, .{});
    defer detail.deinit(alloc);
    try std.testing.expectEqualStrings("A", detail.state.history[0].assistant.user.text);
    var prior = try ctx.store.navigateTree(alloc, &restored, 5);
    defer prior.deinit(alloc);
    try std.testing.expectEqualStrings("B", restored.state.history[1].assistant.user.text);
}

test "session tree restart closes checkpoint-owned open turn through a new graph generation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "open-tree", ctx.workspace);
    defer initial.deinit(alloc);
    var prior_revision: u64 = 0;
    var prior_bytes: []u8 = undefined;
    {
        var writer = try ctx.store.startWritableSession(alloc, initial);
        defer writer.deinit(alloc);
        try sessionTreeAppend(alloc, &writer, "A", "answer A");
        try writer.setTreeLabel(alloc, 2, "A");
        _ = try writer.commitContextCompaction(alloc, .{ .summary = @constCast("summary A"), .removed_turn_count = 1, .compaction_count = 1 }, .{ .user = .{ .text = @constCast("active request") }, .assistant = @constCast("") }, null, 30);
        prior_revision = (try session_tree.revision(&writer.log.dir)).?;
        prior_bytes = try writer.conversation_writer.readAllForTest(alloc);
    }
    defer alloc.free(prior_bytes);
    var resumed = try ctx.store.resumeForWrite(alloc, initial.id);
    defer resumed.deinit(alloc);
    try std.testing.expect(!resumed.conversation_writer.turn_open);
    try std.testing.expectEqual(@as(usize, 2), resumed.state.history.len);
    try std.testing.expectEqualStrings("active request", resumed.state.history[1].interrupted.user.text);
    var snapshot = try ctx.store.treeSnapshot(alloc, initial.id);
    defer snapshot.deinit();
    try std.testing.expect(snapshot.revision > prior_revision);
    try std.testing.expectEqual(std.meta.Tag(session_event.ConversationEvent).interrupted, snapshot.entries[snapshot.entries.len - 1].kind);
    var name: [64]u8 = undefined;
    var old = try resumed.log.dir.dir.openFile(std.testing.io, try std.fmt.bufPrint(&name, "tree-{d}.jsonl", .{prior_revision}), .{});
    defer old.close(std.testing.io);
    const old_bytes = try io_mod.readFileToEnd(alloc, &old, 64 * 1024);
    defer alloc.free(old_bytes);
    try std.testing.expectEqualStrings(prior_bytes, old_bytes);
}

test "session tree built binary reads selected archive instead of abandoned linear log" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const product_z = std.c.getenv("REIRIN_TEST_PRODUCT_EXE") orelse return error.TestProductExecutableMissing;
    const product = std.mem.sliceTo(product_z, 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "binary-tree", ctx.workspace);
    defer initial.deinit(alloc);
    {
        var writer = try ctx.store.startWritableSession(alloc, initial);
        defer writer.deinit(alloc);
        try sessionTreeAppend(alloc, &writer, "selected request", "SELECTED_REPLY_731");
        try sessionTreeAppend(alloc, &writer, "abandoned request", "ABANDONED_REPLY_842");
        var selection = try ctx.store.navigateTree(alloc, &writer, 2);
        defer selection.deinit(alloc);
    }
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", ctx.home);
    const result = try std.process.run(alloc, std.testing.io, .{
        .argv = &.{ product, "session", "--id", initial.id, "--json" },
        .cwd = .{ .path = ctx.workspace },
        .environ_map = &environment,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4096),
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try std.testing.expectEqualStrings("", result.stderr);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.stdout, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("history_len").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "SELECTED_REPLY_731") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ABANDONED_REPLY_842") == null);
}

test "native subagent control opens do not decode conversation payloads" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "control-only", ctx.workspace);
    defer initial.deinit(alloc);
    {
        var writer = try ctx.store.startWritableSession(alloc, initial);
        defer writer.deinit(alloc);
        try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "events.jsonl", "invalid conversation\n");
    }
    var writable = try ctx.store.openSubagentControlCapabilityWritable(alloc, initial.id, .{});
    defer writable.deinit();
    var entry = try writable.atomicReplace(alloc, .subagent_control, "owner.json", "control sentinel");
    defer entry.deinit(alloc);
    var readonly = try ctx.store.openSubagentControlCapabilityReadOnly(alloc, initial.id, .{});
    defer readonly.deinit();
    var file = try readonly.openFileReadOnly(alloc, .subagent_control, "owner.json");
    defer file.deinit();
    const bytes = try file.readToEnd(alloc, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("control sentinel", bytes);
    try std.testing.expectError(error.InvalidConversationFrame, ctx.store.resumeForWrite(alloc, initial.id));
}

test "native subagent control admission preserves identity and path checks" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "control-identity", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    var metadata = (try session_log.readConversationMetadata(alloc, &writer.log.dir)).?;
    defer metadata.deinit();
    metadata.value.id = "different-id";
    const mismatched = try session_codec.encodeSessionMetadata(alloc, metadata.value);
    defer alloc.free(mismatched);
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "session.json", mismatched);
    try std.testing.expectError(error.SessionStoreUnavailable, ctx.store.openSubagentControlCapabilityReadOnly(alloc, initial.id, .{}));
    metadata.value.id = initial.id;
    const valid = try session_codec.encodeSessionMetadata(alloc, metadata.value);
    defer alloc.free(valid);
    try io_mod.durableReplaceVerified(alloc, &writer.log.dir, "session.json", valid);
    try writer.log.dir.dir.deleteFile(io_mod.getIo(), "events.jsonl");
    try writer.log.dir.dir.symLink(io_mod.getIo(), "session.json", "events.jsonl", .{});
    try std.testing.expectError(error.SessionPathUnsafe, ctx.store.openSubagentControlCapabilityWritable(alloc, initial.id, .{}));
}

test "recovery no-op validates supporting state before advising normal resume" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "recovery-supporting-state", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    writer.deinit(alloc);
    var dir = try ctx.store.openSessionDir(initial.id);
    defer dir.close();

    // Reuse one healthy session: each case damages only its own supporting
    // file, rather than rebuilding and syncing an unrelated session layout.
    for ([_]struct { name: []const u8, expected: anyerror }{
        .{ .name = "permissions.json", .expected = error.InvalidPermissionState },
        .{ .name = "recovery.json", .expected = error.InvalidRecoveryCheckpoint },
    }) |case| {
        try writeFixtureEntry(alloc, ctx.store, initial.id, case.name, "{broken");
        try std.testing.expectError(case.expected, ctx.store.loadReadOnly(alloc, initial.id));
        try std.testing.expectError(case.expected, ctx.store.recoverSessionCopy(alloc, initial.id, .{}));
        try dir.dir.deleteFile(std.testing.io, case.name);
    }
    try std.testing.expectError(error.SessionRecoveryNotNeeded, ctx.store.recoverSessionCopy(alloc, initial.id, .{}));
}

test "recovery copy preserves spilled diff artifacts end to end" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(
        alloc,
        "recovery-spilled-diff",
        ctx.workspace,
    );
    defer initial.deinit(alloc);

    const previous = "RECOVERY_PREVIOUS_0123456789abcdef\n" ** 300;
    const after = "RECOVERY_AFTER_0123456789abcdef\n" ** 300;
    const output = "edited source.zig";
    const output_handle = try testStoredResultHandle(
        alloc,
        "recovery-edit",
        "edit_file",
        output,
    );
    defer alloc.free(output_handle);
    var calls = [_]core_types.ToolCall{.{
        .id = "recovery-edit",
        .name = "edit_file",
        .arguments_json = "{}",
    }};
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("recovery-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast(output),
        .output_handle = output_handle,
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
        .committed_file_presentation = .{
            .path = "source.zig",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .previous_content = previous,
            .after_content = after,
        },
    }};
    var steps = [_]core_types.ToolExecutionStep{.{
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("edit source.zig") },
        .assistant = @constCast("edit finished"),
        .execution = .{ .tool_steps = &steps },
    } }};
    initial.history = try session.snapshotOwnedContextHistory(
        alloc,
        &history,
    );

    var source = try ctx.store.startWritableSession(alloc, initial);
    var source_owned = true;
    defer if (source_owned) source.deinit(alloc);
    var output_artifact = try (try source.childCapability()).atomicReplace(
        alloc,
        .tool_results,
        output_handle,
        output,
    );
    output_artifact.deinit(alloc);
    const source_handle = try alloc.dupe(
        u8,
        source.state.history[0].assistant.execution.tool_steps[0].tool_results[0].committed_file_presentation.?.content_handle.?,
    );
    defer alloc.free(source_handle);
    source.deinit(alloc);
    source_owned = false;

    const source_dir = try sessionDirPath(
        alloc,
        ctx.store.sessions_dir,
        initial.id,
    );
    defer alloc.free(source_dir);
    const source_events_path = try std.fs.path.join(
        alloc,
        &.{ source_dir, "events.jsonl" },
    );
    defer alloc.free(source_events_path);
    {
        var events = try std.Io.Dir.openFileAbsolute(
            io_mod.getIo(),
            source_events_path,
            .{ .mode = .read_write },
        );
        defer events.close(io_mod.getIo());
        const stat = try events.stat(io_mod.getIo());
        try events.writePositionalAll(
            io_mod.getIo(),
            "invalid recovery tail\n",
            stat.size,
        );
        try events.sync(io_mod.getIo());
    }
    const source_before = before: {
        var file = try std.Io.Dir.openFileAbsolute(
            io_mod.getIo(),
            source_events_path,
            .{},
        );
        defer file.close(io_mod.getIo());
        break :before try io_mod.readFileToEnd(
            alloc,
            &file,
            16 * 1024 * 1024,
        );
    };
    defer alloc.free(source_before);

    var recovery = try ctx.store.recoverSessionCopy(
        alloc,
        initial.id,
        .{},
    );
    defer recovery.deinit(alloc);
    try std.testing.expectEqual(store_types.SessionRecoveryStatus.recovered, recovery.status);
    const source_after = after_recovery: {
        var file = try std.Io.Dir.openFileAbsolute(
            io_mod.getIo(),
            source_events_path,
            .{},
        );
        defer file.close(io_mod.getIo());
        break :after_recovery try io_mod.readFileToEnd(
            alloc,
            &file,
            16 * 1024 * 1024,
        );
    };
    defer alloc.free(source_after);
    try std.testing.expectEqualStrings(source_before, source_after);

    var recovered = try ctx.store.loadReadOnly(
        alloc,
        recovery.recovered_session_id,
    );
    defer recovered.deinit(alloc);
    const recovered_result = recovered.history[0].assistant.execution.tool_steps[0].tool_results[0];
    const recovered_handle = recovered_result.committed_file_presentation.?.content_handle.?;
    try std.testing.expectEqualStrings(source_handle, recovered_handle);
    const recovered_dir = try sessionDirPath(
        alloc,
        ctx.store.sessions_dir,
        recovery.recovered_session_id,
    );
    defer alloc.free(recovered_dir);
    const recovered_result_dir = try std.fs.path.join(
        alloc,
        &.{ recovered_dir, "tool-results" },
    );
    defer alloc.free(recovered_result_dir);
    var recovered_children = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        recovered_result_dir,
        .tool_results,
        .read_only,
    );
    defer recovered_children.deinit();
    var pack = try result_store.loadDiffContentManaged(
        alloc,
        &recovered_children,
        recovered_result.tool_call_id,
        recovered_handle,
    );
    defer pack.deinit(alloc);
    try std.testing.expectEqualStrings(previous, pack.previous_content.?);
    try std.testing.expectEqualStrings(after, pack.after_content.?);
}

fn makeRawSessionsEntry(store: Store, name: []const u8) !void {
    const sessions = store.canonical_root.sessions orelse return error.TestExpectedEqual;
    sessions.dir.createDir(
        io_mod.getIo(),
        name,
        io_mod.private_dir_permissions,
    ) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn writeRawFile(path: []const u8, text: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true, .permissions = io_mod.private_file_permissions });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

fn writeSessionFixture(alloc: Allocator, store: Store, id: []const u8, text: []const u8) ![]u8 {
    try makeSessionDir(alloc, store, id);
    const path = try sessionJsonPath(alloc, store.sessions_dir, id);
    try writeRawFile(path, text);
    return path;
}

/// Writes a current-format session whose discovery recency is `updated_at_ms`.
fn writeSummaryFixture(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    workspace_root: []const u8,
    updated_at_ms: i64,
    history_len: usize,
) !void {
    try writeConversationFixture(alloc, store, id, workspace_root, updated_at_ms, history_len, "saved");
    // Discovery ranks committed history by the log mtime; pin it to the fixture recency.
    var directory = try store.openSessionDir(id);
    defer directory.close();
    var events = try directory.dir.openFile(std.testing.io, "events.jsonl", .{});
    defer events.close(std.testing.io);
    const stamp: std.Io.Timestamp = .{ .nanoseconds = @as(i96, updated_at_ms) * std.time.ns_per_ms };
    try events.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = stamp }, .modify_timestamp = .{ .new = stamp } });
}

fn makeTaggedHistoryPageTurns(
    alloc: Allocator,
    count: usize,
    label: []const u8,
) ![]session.HistoryTurn {
    const history = try alloc.alloc(session.HistoryTurn, count);
    var initialized: usize = 0;
    errdefer {
        for (history[0..initialized]) |turn| session.freeHistoryTurn(alloc, turn);
        mem_utils.free(alloc, history);
    }
    for (history, 0..) |*turn, index| {
        const prompt = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ label, index });
        defer mem_utils.free(alloc, prompt);
        turn.* = try session.makeAssistantTurn(alloc, prompt, "saved response");
        initialized += 1;
        try session.copyWorkIdToTurn(alloc, turn, prompt);
    }
    return history;
}

fn replaceHistoryPageTurnsFixture(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    updated_at_ms: i64,
    history: []const session.HistoryTurn,
) !void {
    var writable = try store.resumeForWrite(alloc, id);
    defer writable.deinit(alloc);
    for (history, 0..) |turn, index| {
        _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .work_id = if (session.historyTurnWorkId(turn)) |id_value|
                @constCast(id_value)
            else
                null,
            .turn = turn,
        } }, updated_at_ms + @as(i64, @intCast(index)));
    }
}

fn createHistoryPageFixture(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    workspace_root: []const u8,
    count: usize,
    label: []const u8,
) !void {
    try writeConversationFixture(alloc, store, id, workspace_root, 10, count, label);
}

fn writeConversationFixture(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    workspace_root: []const u8,
    updated_at_ms: i64,
    count: usize,
    label: []const u8,
) !void {
    // Read-path fixtures do not need a live writer lifecycle or one durable
    // commit per turn. Encode the actual on-disk contract in one bounded write.
    const metadata = try session_codec.encodeSessionMetadata(alloc, .{
        .id = id,
        .origin_workspace_root = workspace_root,
        .workspace_root = workspace_root,
        .created_at_ms = @min(updated_at_ms, 10),
        .updated_at_ms = updated_at_ms,
        .conversation_language = "en",
        .model = "test/model",
        .effort = "high",
        .fast_mode = false,
    });
    defer alloc.free(metadata);
    const path = try writeSessionFixture(alloc, store, id, metadata);
    defer alloc.free(path);
    var directory = try store.openSessionDir(id);
    defer directory.close();
    try prepareWritableSessionDir(directory.dir);
    var events: std.Io.Writer.Allocating = .init(alloc);
    defer events.deinit();
    for (0..count) |index| {
        const prompt = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ label, index });
        defer alloc.free(prompt);
        const timestamp: i64 = 20 + @as(i64, @intCast(index));
        for ([_]session_event.ConversationEvent{
            .{ .user = .{ .text = prompt } },
            .{ .assistant = .{ .text = "saved response" } },
            .{ .turn_completed = .{} },
        }, 0..) |event, offset| {
            try session_event.appendConversationFrame(&events, .{
                .seq = @intCast(index * 3 + offset + 1),
                .timestamp_ms = timestamp,
                .event = event,
            });
        }
    }
    try writeFixtureEntry(alloc, store, id, "events.jsonl", events.written());
}

fn expectHistoryPagePrompts(page: HistoryPage, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, page.turns.len);
    for (page.turns, expected) |turn, prompt| {
        switch (turn) {
            .assistant => |assistant| try std.testing.expectEqualStrings(prompt, assistant.user.text),
            else => return error.TestExpectedEqual,
        }
    }
}

fn readFixtureFile(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    name: []const u8,
    max_bytes: usize,
) ![]u8 {
    const session_dir = try sessionDirPath(alloc, store.sessions_dir, id);
    defer mem_utils.free(alloc, session_dir);
    const path = try std.fs.path.join(alloc, &.{ session_dir, name });
    defer mem_utils.free(alloc, path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

fn writeFixtureEntry(
    alloc: Allocator,
    store: Store,
    id: []const u8,
    name: []const u8,
    bytes: []const u8,
) !void {
    const session_dir = try sessionDirPath(alloc, store.sessions_dir, id);
    defer mem_utils.free(alloc, session_dir);
    const path = try std.fs.path.join(alloc, &.{ session_dir, name });
    defer mem_utils.free(alloc, path);
    try writeRawFile(path, bytes);
}

const LatestBarrierFailure = struct {
    injected_error: anyerror,
    completed_count: usize = 0,

    fn callback(context: ?*anyopaque, boundary: session_log.Boundary) !void {
        const self: *LatestBarrierFailure = @ptrCast(@alignCast(context.?));
        switch (boundary) {
            .latest_barrier_completed => {
                self.completed_count += 1;
                return self.injected_error;
            },
        }
    }

    fn options(self: *LatestBarrierFailure) ResumeOptions {
        return .{
            .log = .{
                .test_controls = .{
                    .context = self,
                    .boundary_fn = callback,
                },
            },
        };
    }
};

const ResumeInterleavingControl = struct {
    barrier_completed_count: std.atomic.Value(usize) = .init(0),

    fn boundary(context: ?*anyopaque, point: session_log.Boundary) !void {
        const self: *ResumeInterleavingControl = @ptrCast(@alignCast(context.?));
        switch (point) {
            .latest_barrier_completed => _ = self.barrier_completed_count.fetchAdd(1, .seq_cst),
        }
    }

    fn options(self: *ResumeInterleavingControl) ResumeOptions {
        return .{ .log = .{ .test_controls = .{
            .context = self,
            .boundary_fn = boundary,
        } } };
    }
};

test "fresh session usage survives the initial durable event" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(alloc, "initial-usage", ctx.workspace);
    defer state.deinit(alloc);
    try std.testing.expect(state.usage == null);

    var writable = try ctx.store.startWritableSession(alloc, state);
    writable.deinit(alloc);

    var loaded = try ctx.store.loadReadOnly(alloc, state.id);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.usage != null);
    try std.testing.expectEqual(
        session_usage.Availability.complete,
        loaded.usage.?.billing,
    );
}

test "resume last selects conversation metadata without cache files" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var older = try testDurableState(alloc, "cache-free-older", ctx.workspace);
    defer older.deinit(alloc);
    older.updated_at_ms = 10;
    var newer = try testDurableState(alloc, "cache-free-newer", ctx.workspace);
    defer newer.deinit(alloc);
    newer.updated_at_ms = 20;
    {
        var writable = try ctx.store.startWritableSession(alloc, older);
        writable.deinit(alloc);
    }
    {
        var writable = try ctx.store.startWritableSession(alloc, newer);
        writable.deinit(alloc);
    }

    var resumed = try ctx.store.resumeTargetForWrite(
        alloc,
        .last,
        ctx.workspace,
        .{},
    );
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("cache-free-newer", resumed.active_id);
}

test "conversation history pages remain complete after model compaction" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var state = try testDurableState(alloc, "cache-free-pages", ctx.workspace);
    defer state.deinit(alloc);
    {
        var writable = try ctx.store.startWritableSession(alloc, state);
        defer writable.deinit(alloc);
        const turns = [_]session.HistoryTurn{
            .{ .assistant = .{
                .user = .{ .text = @constCast("old question") },
                .assistant = @constCast("old answer"),
            } },
            .{ .compacted_summary = .{
                .summary = @constCast("<context_handoff>summary</context_handoff>"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            } },
            .{ .assistant = .{
                .user = .{ .text = @constCast("new question") },
                .assistant = @constCast("new answer"),
            } },
        };
        for (turns, 0..) |turn, index| {
            _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = @intCast(index + 1),
                .total_output_tokens = @intCast(index + 1),
                .turn = turn,
            } }, @intCast(20 + index));
        }
    }

    var newest = try ctx.store.loadHistoryPage(
        alloc,
        state.id,
        null,
        1,
    );
    defer newest.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), newest.history_len);
    try std.testing.expectEqual(@as(usize, 1), newest.turns.len);
    try std.testing.expectEqualStrings("new question", newest.turns[0].assistant.user.text);
    try std.testing.expect(newest.next_cursor != null);

    var older = try ctx.store.loadHistoryPage(
        alloc,
        state.id,
        newest.next_cursor,
        1,
    );
    defer older.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), older.turns.len);
    try std.testing.expectEqualStrings("old question", older.turns[0].assistant.user.text);
    try std.testing.expect(older.next_cursor == null);
}

test "snapcompact checkpoint frames persist once and degrade with a note when missing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var state = try testDurableState(alloc, "snapcompact-frames", ctx.workspace);
    defer state.deinit(alloc);
    const png = "\x89PNG\r\n\x1a\nsnapcompact page bytes";
    const frame = try image_attachments.captureInlineImageBytesInMemory(alloc, 3, "image/png", png);
    defer core_types.freeImageAttachment(alloc, frame);
    const summary = "<context_handoff>archive guide</context_handoff>";
    {
        var writable = try ctx.store.startWritableSession(alloc, state);
        defer writable.deinit(alloc);
        _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 1,
            .total_output_tokens = 1,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("old question") },
                .assistant = @constCast("old answer"),
            } },
        } }, 20);
        _ = try writable.commitContextCompaction(alloc, .{
            .summary = @constCast(summary),
            .removed_turn_count = 1,
            .compaction_count = 1,
            .frames = @constCast(&[_]core_types.ImageAttachment{frame}),
        }, null, null, 21);
    }
    // The event log stores only the locator and digest, never the bytes.
    var session_dir = try ctx.store.openSessionDir(state.id);
    defer session_dir.close();
    const log = try session_dir.dir.readFileAlloc(std.testing.io, "events.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(log);
    const leaf = try std.fmt.allocPrint(alloc, "image-3-{s}.bin", .{frame.snapshot_sha256.?[0..16]});
    defer alloc.free(leaf);
    try std.testing.expect(std.mem.find(u8, log, leaf) != null);
    try std.testing.expect(std.mem.find(u8, log, "snapcompact page bytes") == null);
    try std.testing.expect(std.mem.find(u8, log, "\"inline_data\":null") != null);

    {
        var resumed = try ctx.store.resumeForWrite(alloc, state.id);
        defer resumed.deinit(alloc);
        const checkpoint = resumed.state.history[resumed.state.history.len - 1].compacted_summary;
        try std.testing.expectEqualStrings(summary, checkpoint.summary);
        try std.testing.expectEqual(@as(usize, 1), checkpoint.frames.len);
        var verified = try image_attachments.loadVerifiedSnapshot(alloc, checkpoint.frames[0], .{});
        defer verified.deinit(alloc);
        try std.testing.expectEqualStrings(png, verified.bytes);
    }

    var images_dir = try session_dir.dir.openDir(std.testing.io, "images", .{});
    defer images_dir.close(std.testing.io);
    try images_dir.deleteFile(std.testing.io, leaf);
    var resumed = try ctx.store.resumeForWrite(alloc, state.id);
    defer resumed.deinit(alloc);
    const checkpoint = resumed.state.history[resumed.state.history.len - 1].compacted_summary;
    try std.testing.expectEqual(@as(usize, 0), checkpoint.frames.len);
    try std.testing.expect(std.mem.startsWith(u8, checkpoint.summary, summary));
    try std.testing.expect(std.mem.endsWith(u8, checkpoint.summary, core_types.snapcompact_frames_unavailable_note));
}

test "pristine session discard removes uncommitted sessions with or without usage checkpoints" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    for ([_]bool{ false, true }) |with_usage| {
        var state = try testDurableState(alloc, if (with_usage) "discard-usage" else "discard-empty", ctx.workspace);
        defer state.deinit(alloc);
        var writable = try ctx.store.startWritableSession(alloc, state);
        if (with_usage) {
            var usage = session_usage.Usage.initFresh();
            defer usage.deinit(alloc);
            const sequence = try usage.reserveInvocation(.general);
            usage.finishInvocation(sequence, 0, .unbilled);
            var snapshot = try usage.snapshot(alloc);
            defer snapshot.deinit(alloc);
            _ = try writable.appendEvent(alloc, .{ .usage_checkpointed = .{ .usage = snapshot } }, 20);
        }
        try std.testing.expectEqual(PristineDiscardDisposition.discarded, ctx.store.discardPristineStartedSession(alloc, &writable));
        try std.testing.expectError(error.SessionNotFound, ctx.store.loadReadOnly(alloc, state.id));
        try std.testing.expectError(error.SessionNotFound, ctx.store.openSessionDir(state.id));
        var listed = try ctx.store.list(alloc);
        defer freeSummaries(alloc, &listed);
        try std.testing.expectEqual(@as(usize, 0), listed.items.len);
        try std.testing.expectError(error.NoSavedSessions, ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{}));
    }
}

test "pristine discard retains active recovery and permits cleared recovery" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("prompt") },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };

    var active_state = try testDurableState(alloc, "active-recovery", ctx.workspace);
    defer active_state.deinit(alloc);
    var active = try ctx.store.startWritableSession(alloc, active_state);
    _ = try active.appendEvent(
        alloc,
        .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } },
        20,
    );
    try std.testing.expectEqual(
        PristineDiscardDisposition.retained,
        ctx.store.discardPristineStartedSession(alloc, &active),
    );

    var cleared_state = try testDurableState(alloc, "cleared-recovery", ctx.workspace);
    defer cleared_state.deinit(alloc);
    var cleared = try ctx.store.startWritableSession(alloc, cleared_state);
    _ = try cleared.appendEvent(
        alloc,
        .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } },
        30,
    );
    _ = try cleared.appendEvent(
        alloc,
        .{ .recovery_checkpoint_cleared = .{} },
        40,
    );
    try std.testing.expectEqual(
        PristineDiscardDisposition.discarded,
        ctx.store.discardPristineStartedSession(alloc, &cleared),
    );
}

test "pristine discard refuses resumed and committed writers" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var resumed_state = try testDurableState(alloc, "discard-resumed", ctx.workspace);
    defer resumed_state.deinit(alloc);
    var created = try ctx.store.startWritableSession(alloc, resumed_state);
    created.deinit(alloc);
    var resumed = try ctx.store.resumeForWrite(alloc, resumed_state.id);
    try std.testing.expectEqual(
        PristineDiscardDisposition.retained,
        ctx.store.discardPristineStartedSession(alloc, &resumed),
    );
    var resumed_loaded = try ctx.store.loadReadOnly(alloc, resumed_state.id);
    resumed_loaded.deinit(alloc);

    var committed_state = try testDurableState(alloc, "discard-committed", ctx.workspace);
    defer committed_state.deinit(alloc);
    var committed = try ctx.store.startWritableSession(alloc, committed_state);
    _ = try committed.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .fast_mode = true } },
        20,
    );
    try std.testing.expectEqual(
        PristineDiscardDisposition.retained,
        ctx.store.discardPristineStartedSession(alloc, &committed),
    );
    var committed_loaded = try ctx.store.loadReadOnly(alloc, committed_state.id);
    defer committed_loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), committed_loaded.history.len);
    try std.testing.expect(committed_loaded.preferences.fast_mode);
}

test "committed session deletion consumes its exact writer" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(alloc, "delete-committed", ctx.workspace);
    defer state.deinit(alloc);
    var writable = try ctx.store.startWritableSession(alloc, state);
    _ = try writable.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .fast_mode = true } },
        20,
    );

    try std.testing.expectEqual(
        PristineDiscardDisposition.discarded,
        ctx.store.deleteCommittedSession(alloc, &writable),
    );
    try std.testing.expectError(
        error.SessionNotFound,
        ctx.store.loadReadOnly(alloc, state.id),
    );
}

test "committed parent deletion removes exactly its marked direct child" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var parent_state = try testDurableState(alloc, "delete-parent", ctx.workspace);
    defer parent_state.deinit(alloc);
    var parent = try ctx.store.startWritableSession(alloc, parent_state);
    _ = try parent.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .fast_mode = true } },
        20,
    );

    var child_state = try testDurableState(alloc, "delete-child", ctx.workspace);
    defer child_state.deinit(alloc);
    var child = try ctx.store.startWritableSession(alloc, child_state);
    child.deinit(alloc);

    var parent_capability = try ctx.store.openSubagentControlCapabilityWritable(
        alloc,
        parent_state.id,
        .{},
    );
    defer parent_capability.deinit();
    var children_entry = try parent_capability.atomicReplace(
        alloc,
        .subagent_control,
        "children.json",
        "{\"schema_version\":7,\"parent_id\":\"delete-parent\",\"generation\":1,\"children\":[{\"id\":\"delete-child\"}]}",
    );
    children_entry.deinit(alloc);

    var child_capability = try ctx.store.openSubagentControlCapabilityWritable(
        alloc,
        child_state.id,
        .{},
    );
    defer child_capability.deinit();
    var owner_entry = try child_capability.atomicReplace(
        alloc,
        .subagent_control,
        "owner.json",
        "{\"schema_version\":1,\"parent_id\":\"delete-parent\"}",
    );
    owner_entry.deinit(alloc);

    try std.testing.expectEqual(
        PristineDiscardDisposition.discarded,
        ctx.store.deleteCommittedSession(alloc, &parent),
    );
    try std.testing.expectError(
        error.SessionNotFound,
        ctx.store.loadReadOnly(alloc, parent_state.id),
    );
    try std.testing.expectError(
        error.SessionNotFound,
        ctx.store.loadReadOnly(alloc, child_state.id),
    );
}

test "pristine discard refuses a writer from a different Store root" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home-a");
    try tmp.dir.createDirPath(io_mod.getIo(), "home-b");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-a");
    defer alloc.free(home_a);
    const home_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-b");
    defer alloc.free(home_b);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var store_a = try Store.initFromHome(alloc, home_a, workspace);
    defer store_a.deinit(alloc);
    var store_b = try Store.initFromHome(alloc, home_b, workspace);
    defer store_b.deinit(alloc);

    var state_a = try testDurableState(alloc, "shared-root-session", workspace);
    defer state_a.deinit(alloc);
    var state_b = try testDurableState(alloc, "shared-root-session", workspace);
    defer state_b.deinit(alloc);
    var writer_a = try store_a.startWritableSession(alloc, state_a);
    var writer_b = try store_b.startWritableSession(alloc, state_b);
    writer_b.deinit(alloc);

    const disposition = store_b.discardPristineStartedSession(alloc, &writer_a);
    try std.testing.expectEqual(PristineDiscardDisposition.retained, disposition);

    var loaded_a = try store_a.loadReadOnly(alloc, state_a.id);
    defer loaded_a.deinit(alloc);
    var loaded_b = try store_b.loadReadOnly(alloc, state_b.id);
    defer loaded_b.deinit(alloc);
}

test "latest discovery retries only one namespace loss" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    const retryable = [_]anyerror{
        error.SessionNotFound,
        error.FileNotFound,
    };
    for (retryable) |injected_error| {
        var failure = LatestBarrierFailure{ .injected_error = injected_error };
        try std.testing.expectError(
            injected_error,
            ctx.store.resumeTargetForWrite(
                alloc,
                .last,
                ctx.workspace,
                failure.options(),
            ),
        );
        try std.testing.expectEqual(@as(usize, 2), failure.completed_count);
    }

    const non_retryable = [_]anyerror{
        error.OutOfMemory,
        error.SessionBusy,
        error.SessionLockUnsupported,
        error.SessionAuthorityBoundaryUnavailable,
        error.SessionCommitBoundaryUnavailable,
        error.InvalidSessionFormat,
        error.SessionPathUnsafe,
    };
    for (non_retryable) |injected_error| {
        var failure = LatestBarrierFailure{ .injected_error = injected_error };
        try std.testing.expectError(
            injected_error,
            ctx.store.resumeTargetForWrite(
                alloc,
                .last,
                ctx.workspace,
                failure.options(),
            ),
        );
        try std.testing.expectEqual(@as(usize, 1), failure.completed_count);
    }

    var empty_control = ResumeInterleavingControl{};
    try std.testing.expectError(
        error.NoSavedSessions,
        ctx.store.resumeTargetForWrite(
            alloc,
            .last,
            ctx.workspace,
            empty_control.options(),
        ),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        empty_control.barrier_completed_count.load(.seq_cst),
    );
}

test "a writable session publishes latest after its Store is deinitialized" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var store = try Store.initFromHome(alloc, home, workspace);
    var state = try testDurableState(alloc, "writer-outlives-store", workspace);
    defer state.deinit(alloc);
    var writer = try store.startWritableSession(alloc, state);
    store.deinit(alloc);

    _ = try writer.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .fast_mode = true } },
        20,
    );
    writer.deinit(alloc);

    var verifier = try Store.initFromHome(alloc, home, workspace);
    defer verifier.deinit(alloc);
    var resumed = try verifier.resumeTargetForWrite(
        alloc,
        .last,
        workspace,
        .{},
    );
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("writer-outlives-store", resumed.state.id);
    try std.testing.expectEqual(@as(i64, 20), resumed.state.updated_at_ms);
}

test "writable session child capability remains stable after owner move" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(
        alloc,
        "session-child-capability-owner-move",
        ctx.workspace,
    );
    defer state.deinit(alloc);

    var original = try ctx.store.startWritableSession(alloc, state);
    const borrowed_before_move = try original.childCapability();
    var moved = original;
    original = undefined;
    defer moved.deinit(alloc);

    const borrowed_after_move = try moved.childCapability();
    try std.testing.expect(borrowed_before_move == borrowed_after_move);

    var artifact = try borrowed_before_move.createExclusiveFile(alloc, .tool_results, "retained.txt");
    try artifact.writeAll("artifact after owner move");
    artifact.deinit();
    var reopened = try borrowed_after_move.openFileReadOnly(alloc, .tool_results, "retained.txt");
    defer reopened.deinit();
    const bytes = try reopened.readToEnd(alloc, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("artifact after owner move", bytes);
}

test "doctor inspection bounds valid session entries and reports whether enumeration is exhausted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try makeRawSessionsEntry(ctx.store, "not a session");
    for ([_][]const u8{ "doctor-0", "doctor-1", "doctor-2" }) |id| try makeSessionDir(alloc, ctx.store, id);
    for ([_]struct { limit: usize, count: usize, truncated: bool }{
        .{ .limit = 2, .count = 2, .truncated = true },
        .{ .limit = 4, .count = 3, .truncated = false },
    }) |case| {
        var result = try ctx.store.inspectForDoctorBounded(alloc, case.limit);
        defer result.deinit(alloc);
        try std.testing.expectEqual(case.truncated, result.truncated);
        try std.testing.expectEqual(case.count, result.inspected_count);
        try std.testing.expectEqual(case.count, result.diagnostics.items.len);
        for (result.diagnostics.items) |diagnostic| try std.testing.expectEqual(DoctorIssueKind.canonical_state_invalid, diagnostic.kind);
    }
    var full = try ctx.store.inspectForDoctor(alloc);
    defer freeDoctorDiagnostics(alloc, &full);
    try std.testing.expectEqual(@as(usize, 3), full.items.len);
}

test "doctor reports unsafe managed child artifacts" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX private directory permissions are unavailable");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(alloc, "doctor-child-unsafe", ctx.workspace);
    defer state.deinit(alloc);
    var writable = try ctx.store.startWritableSession(alloc, state);
    writable.deinit(alloc);

    const session_path = try sessionDirPath(alloc, ctx.store.sessions_dir, state.id);
    defer alloc.free(session_path);
    var session_dir = try std.Io.Dir.openDirAbsolute(
        io_mod.getIo(),
        session_path,
        .{ .iterate = true },
    );
    defer session_dir.close(io_mod.getIo());
    try session_dir.createDir(
        io_mod.getIo(),
        "tool-results",
        std.Io.File.Permissions.fromMode(0o755),
    );
    var managed_dir = try session_dir.openDir(
        io_mod.getIo(),
        "tool-results",
        .{ .iterate = true, .follow_symlinks = false },
    );
    defer managed_dir.close(io_mod.getIo());
    try managed_dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o755));

    var diagnostics = try ctx.store.inspectForDoctor(alloc);
    defer freeDoctorDiagnostics(alloc, &diagnostics);
    var found = false;
    for (diagnostics.items) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.session_id, state.id) and
            diagnostic.kind == .unsafe_path)
        {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

fn testStoredResultHandle(
    alloc: Allocator,
    call_id: []const u8,
    tool_name: []const u8,
    bytes: []const u8,
) ![]u8 {
    var call_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(call_id, &call_digest, .{});
    const call_hex = std.fmt.bytesToHex(call_digest[0..8].*, .lower);
    var content_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &content_digest, .{});
    const content_hex = std.fmt.bytesToHex(content_digest[0..8].*, .lower);
    return std.fmt.allocPrint(
        alloc,
        "result-{s}-{s}-{s}.txt",
        .{ tool_name, &call_hex, &content_hex },
    );
}

fn testDiffContentHandle(
    alloc: Allocator,
    call_id: []const u8,
    bytes: []const u8,
) ![]u8 {
    var call_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(call_id, &call_digest, .{});
    const call_hex = std.fmt.bytesToHex(call_digest[0..8].*, .lower);
    var content_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &content_digest, .{});
    const content_hex = std.fmt.bytesToHex(content_digest[0..8].*, .lower);
    return std.fmt.allocPrint(
        alloc,
        "diff-{s}-{s}.json",
        .{ &call_hex, &content_hex },
    );
}

test "recovery command replay allocation failures propagate without changing source" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "source");
    try tmp.dir.createDirPath(std.testing.io, "target");
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_path);
    const target_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target");
    defer alloc.free(target_path);
    var source = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, source_path, .command_artifacts, .writable);
    defer source.deinit();
    var target = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, target_path, .command_artifacts, .writable);
    defer target.deinit();
    const capture = try command_replay_store.Capture.create(alloc, 1024, &source);
    defer alloc.destroy(capture);
    defer capture.discard(alloc);
    capture.appendAccepted(alloc, .stdout, "retained command bytes");
    const replay = capture.retain(alloc) orelse return error.TestExpectedReplay;
    try std.testing.expect(replay == .available);
    var source_file = try source.openFileReadOnly(alloc, .command_artifacts, replay.available.handle);
    defer source_file.deinit();
    const before = try managedFileDigest(&source_file, replay.available.framed_bytes);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(test_alloc: Allocator, input: *session_child_store.SessionChildCapability, output: *session_child_store.SessionChildCapability, value: core_types.CommandOutputReplay) !void {
            // Each failure run starts from the same absent-target state.
            defer output.delete(.command_artifacts, value.available.handle) catch {};
            try std.testing.expect(!try copyRecoveredCommandReplay(test_alloc, input, output, value));
        }
    }.check, .{ &source, &target, replay });
    try std.testing.expectEqual(before, try managedFileDigest(&source_file, replay.available.framed_bytes));

    const legacy_handle = "reirin-command-replay-legacy.bin";
    const replay_bytes = try alloc.alloc(u8, replay.available.framed_bytes);
    defer alloc.free(replay_bytes);
    try std.testing.expectEqual(
        replay_bytes.len,
        try source_file.readRangeInto(0, replay_bytes),
    );
    {
        var legacy_file = try source.createExclusiveFile(
            alloc,
            .command_artifacts,
            legacy_handle,
        );
        defer legacy_file.deinit();
        try legacy_file.writeAll(replay_bytes);
        try legacy_file.sync();
    }
    defer source.delete(.command_artifacts, legacy_handle) catch {};
    const legacy_replay: core_types.CommandOutputReplay = .{ .available = .{
        .handle = @constCast(legacy_handle),
        .framed_bytes = replay_bytes.len,
    } };
    try std.testing.expect(try copyRecoveredCommandReplay(
        alloc,
        &source,
        &target,
        legacy_replay,
    ));
    defer target.delete(.command_artifacts, legacy_handle) catch {};
}

test "recovery authenticates content-addressed command artifacts" {
    const alloc = std.testing.allocator;
    const contents = "interrupted command artifact";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(contents, &digest, .{});
    const handle = try artifact_digest.contentAddressedHandle(
        alloc,
        "reirin-command-cancelled.log",
        ".log",
        digest,
    );
    defer alloc.free(handle);

    try validateRecoveredManagedChildDigest(
        .command_log,
        handle,
        null,
        null,
        digest,
    );
    try std.testing.expect(recoveredCommandArtifactIsAuthenticated(
        .command_log,
        handle,
    ));
    std.crypto.hash.sha2.Sha256.hash(
        "interrupted command artifacX",
        &digest,
        .{},
    );
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        validateRecoveredManagedChildDigest(
            .command_log,
            handle,
            null,
            null,
            digest,
        ),
    );
}

test "recovery rejects unloadable diff artifacts before promotion" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "source");
    try tmp.dir.createDirPath(std.testing.io, "target");
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_path);
    const target_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target");
    defer alloc.free(target_path);
    var source = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        source_path,
        .tool_results,
        .writable,
    );
    defer source.deinit();
    var target = try session_child_store.SessionChildCapability.initLegacyRoute(
        alloc,
        target_path,
        .tool_results,
        .writable,
    );
    defer target.deinit();

    const call_id = "malformed-edit";
    const malformed = "[]";
    const malformed_handle = try testDiffContentHandle(
        alloc,
        call_id,
        malformed,
    );
    defer alloc.free(malformed_handle);
    var malformed_file = try source.atomicReplace(
        alloc,
        .tool_results,
        malformed_handle,
        malformed,
    );
    malformed_file.deinit(alloc);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        copyRecoveredManagedChild(
            alloc,
            &source,
            &target,
            .diff_content,
            malformed_handle,
            call_id,
            null,
        ),
    );
    try std.testing.expectError(
        error.FileNotFound,
        target.openFileReadOnly(alloc, .tool_results, malformed_handle),
    );

    const oversized = try alloc.alloc(
        u8,
        result_store.diff_content_max_bytes + 1,
    );
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    const oversized_handle = try testDiffContentHandle(
        alloc,
        call_id,
        oversized,
    );
    defer alloc.free(oversized_handle);
    var oversized_file = try source.atomicReplace(
        alloc,
        .tool_results,
        oversized_handle,
        oversized,
    );
    oversized_file.deinit(alloc);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        copyRecoveredManagedChild(
            alloc,
            &source,
            &target,
            .diff_content,
            oversized_handle,
            call_id,
            null,
        ),
    );
    try std.testing.expectError(
        error.FileNotFound,
        target.openFileReadOnly(alloc, .tool_results, oversized_handle),
    );
}

test "recovery canonicalizes inline diff snapshots to the persisted handle" {
    const alloc = std.testing.allocator;
    const content = "recovered-inline-snapshot\n" ** 180;
    var inline_results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("recover-edit"),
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
    }};
    var inline_steps = [_]core_types.ToolExecutionStep{.{ .tool_results = &inline_results }};
    var recovered = try core_types.dupeExecutionMemory(alloc, .{ .tool_steps = &inline_steps });
    defer core_types.freeExecutionMemory(alloc, recovered);

    var target_results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("recover-edit"),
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
            .content_handle = "diff-0123456789abcdef-0123456789abcdef.json",
        },
    }};
    var target_steps = [_]core_types.ToolExecutionStep{.{ .tool_results = &target_results }};
    try canonicalizeRecoveredExecutionFilePresentations(
        alloc,
        &recovered,
        .{ .tool_steps = &target_steps },
    );
    const presentation = recovered.tool_steps[0].tool_results[0].committed_file_presentation.?;
    try std.testing.expect(presentation.previous_content == null);
    try std.testing.expect(presentation.after_content == null);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        presentation.content_handle.?,
    );

    var mismatched_presentation = target_results[0].committed_file_presentation.?;
    mismatched_presentation.path = "src/other.zig";
    var mismatched_results = [_]core_types.PersistedToolResult{target_results[0]};
    mismatched_results[0].committed_file_presentation = mismatched_presentation;
    var mismatched_steps = [_]core_types.ToolExecutionStep{.{ .tool_results = &mismatched_results }};
    var mismatched_recovered = try core_types.dupeExecutionMemory(
        alloc,
        .{ .tool_steps = &inline_steps },
    );
    defer session.freeExecutionMemory(alloc, mismatched_recovered);
    try std.testing.expectError(
        error.SessionRecoveryIndeterminate,
        canonicalizeRecoveredExecutionFilePresentations(
            alloc,
            &mismatched_recovered,
            .{ .tool_steps = &mismatched_steps },
        ),
    );

    const inline_checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("prompt") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &inline_steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };
    const target_checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("prompt") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &target_steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };
    var recovered_state = try testDurableState(alloc, "recovered", "/tmp");
    defer recovered_state.deinit(alloc);
    recovered_state.recovery_checkpoint = try inline_checkpoint.dupe(alloc);
    var target_state = try testDurableState(alloc, "target", "/tmp");
    defer target_state.deinit(alloc);
    target_state.recovery_checkpoint = try target_checkpoint.dupe(alloc);
    try canonicalizeRecoveredCheckpointFilePresentations(
        alloc,
        &recovered_state,
        target_state,
    );
    const checkpoint_presentation = recovered_state.recovery_checkpoint.?.execution.tool_steps[0].tool_results[0].committed_file_presentation.?;
    try std.testing.expect(checkpoint_presentation.previous_content == null);
    try std.testing.expect(checkpoint_presentation.after_content == null);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        checkpoint_presentation.content_handle.?,
    );
}

test "recovery copies diff content artifacts and rejects changed content" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "source");
    try tmp.dir.createDirPath(std.testing.io, "target");
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_path);
    const target_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target");
    defer alloc.free(target_path);
    var source = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, source_path, .tool_results, .writable);
    defer source.deinit();
    var target = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, target_path, .tool_results, .writable);
    defer target.deinit();
    const previous = "before\n" ** 800;
    const after = "after\n" ** 800;
    const handle = try result_store.storeDiffContent(
        alloc,
        source_path,
        "recovered-edit",
        previous,
        after,
        result_store.diff_content_max_bytes,
    );
    defer alloc.free(handle);
    var source_artifact = try source.openFileReadOnly(alloc, .tool_results, handle);
    defer source_artifact.deinit();
    const source_artifact_stat = try source_artifact.stat();
    const source_digest = try managedFileDigest(&source_artifact, source_artifact_stat.size);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        validateRecoveredManagedChildDigest(
            .tool_output,
            handle,
            null,
            null,
            source_digest,
        ),
    );
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("recovered-edit"),
        .tool_name = @constCast("edit_file"),
        .status = .success,
        .output = @constCast("edited source.zig"),
        .output_bytes = 17,
        .stored_output_bytes = 17,
        .committed_file_presentation = .{
            .path = "source.zig",
            .kind = .edited,
            .lines = &.{},
            .additions = 1,
            .deletions = 1,
            .truncated = false,
            .content_handle = handle,
        },
    }};
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_results = &results }};
    var history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Edit source.zig.") },
        .assistant = @constCast("Edited."),
        .execution = .{ .tool_steps = &steps },
    } }};

    results[0].tool_call_id = @constCast("other-edit");
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        copyRecoveredManagedChildren(alloc, &history, null, &source, &target),
    );
    results[0].tool_call_id = @constCast("recovered-edit");
    try std.testing.expect(!try copyRecoveredManagedChildren(alloc, &history, null, &source, &target));
    var copied = try result_store.loadDiffContentManaged(
        alloc,
        &target,
        "recovered-edit",
        handle,
    );
    defer copied.deinit(alloc);
    try std.testing.expectEqualStrings(previous, copied.previous_content.?);
    try std.testing.expectEqualStrings(after, copied.after_content.?);
    try target.delete(.tool_results, handle);

    var checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("Edit source.zig.") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };
    var no_history = [_]session.HistoryTurn{};
    try std.testing.expect(!try copyRecoveredManagedChildren(
        alloc,
        &no_history,
        &checkpoint,
        &source,
        &target,
    ));
    var checkpoint_copied = try result_store.loadDiffContentManaged(
        alloc,
        &target,
        "recovered-edit",
        handle,
    );
    defer checkpoint_copied.deinit(alloc);
    try std.testing.expectEqualStrings(previous, checkpoint_copied.previous_content.?);
    try std.testing.expectEqualStrings(after, checkpoint_copied.after_content.?);
    try target.delete(.tool_results, handle);
    var changed = try source.atomicReplace(alloc, .tool_results, handle, "{}");
    changed.deinit(alloc);
    try std.testing.expectError(
        error.SessionRecoveryBoundaryInvalid,
        copyRecoveredManagedChildren(
            alloc,
            &no_history,
            &checkpoint,
            &source,
            &target,
        ),
    );
}

test "recovery copies tool image artifacts and rejects changed content" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "source");
    try tmp.dir.createDirPath(std.testing.io, "target");
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source");
    defer alloc.free(source_path);
    const target_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target");
    defer alloc.free(target_path);
    var source = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, source_path, .tool_results, .writable);
    defer source.deinit();
    var target = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, target_path, .tool_results, .writable);
    defer target.deinit();
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    const handle = try result_store.storeToolImages(alloc, &source, "screenshot", "mcp_browser", &.{.{
        .data = @constCast(png),
        .mime_type = @constCast("image/png"),
    }});
    defer alloc.free(handle);
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("screenshot"),
        .tool_name = @constCast("mcp_browser"),
        .status = .success,
        .output = @constCast(""),
        .output_bytes = 0,
        .stored_output_bytes = 0,
        .tool_image_handle = handle,
    }};
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_results = &results }};
    var history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Take a screenshot.") },
        .assistant = @constCast("Captured."),
        .execution = .{ .tool_steps = &steps },
    } }};
    try std.testing.expect(!try copyRecoveredManagedChildren(alloc, &history, null, &source, &target));
    const copied = try result_store.loadToolImages(alloc, &target, handle);
    defer core_types.freeToolImages(alloc, copied);
    try std.testing.expectEqual(@as(usize, 1), copied.len);
    try std.testing.expectEqualStrings(png, copied[0].data);
    try std.testing.expect(!try copyRecoveredManagedChildren(alloc, &history, null, &source, &target));
    try target.delete(.tool_results, handle);
    var changed = try source.atomicReplace(alloc, .tool_results, handle, "[]");
    changed.deinit(alloc);
    try std.testing.expectError(error.SessionRecoveryBoundaryInvalid, copyRecoveredManagedChildren(alloc, &history, null, &source, &target));
}

test "session store round trips dotted and maximum-length session IDs" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const maximum_id: [255]u8 = @splat('a');
    for ([_][]const u8{ "session.v3.branch", &maximum_id }) |id| {
        var state = try testDurableState(alloc, id, ctx.workspace);
        defer state.deinit(alloc);
        var started = try ctx.store.startWritableSession(alloc, state);
        started.deinit(alloc);
        var read_only = try ctx.store.loadReadOnly(alloc, id);
        defer read_only.deinit(alloc);
        try std.testing.expectEqualStrings(id, read_only.id);
        var resumed = try ctx.store.resumeForWrite(alloc, id);
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings(id, resumed.state.id);
    }
}

test "session list orders recency then descending ID" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    for ([_]struct { id: []const u8, updated_at_ms: i64 }{
        .{ .id = "older", .updated_at_ms = 2 },
        .{ .id = "tie-a", .updated_at_ms = 9 },
        .{ .id = "tie-b", .updated_at_ms = 9 },
    }) |case| try writeSummaryFixture(alloc, ctx.store, case.id, ctx.workspace, case.updated_at_ms, 0);
    var listed = try ctx.store.list(alloc);
    defer freeSummaries(alloc, &listed);
    try std.testing.expectEqual(@as(usize, 3), listed.items.len);
    for (listed.items, [_][]const u8{ "tie-b", "tie-a", "older" }) |summary, id| {
        try std.testing.expectEqualStrings(id, summary.id);
    }
}

test "session scan probes managed children only when requested" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(alloc, "managed-child-probe", ctx.workspace);
    defer state.deinit(alloc);
    var writable = try ctx.store.startWritableSession(alloc, state);
    {
        var capability = try writable.childCapability();
        var registry = try capability.atomicReplace(
            alloc,
            .subagent_control,
            "children.json",
            "{\"schema_version\":7,\"parent_id\":\"managed-child-probe\",\"generation\":1,\"children\":[{\"id\":\"probe-child\"}]}",
        );
        registry.deinit(alloc);
    }
    writable.deinit(alloc);

    var shallow = try ctx.store.scanSessionSummariesWithDiagnostics(
        alloc,
        .read_only_list,
        .{},
    );
    defer shallow.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), shallow.summaries.items.len);
    try std.testing.expect(!shallow.summaries.items[0].has_managed_children);

    var probing = try ctx.store.scanSessionSummariesWithDiagnostics(
        alloc,
        .read_only_list,
        .{ .probe_managed_children = true },
    );
    defer probing.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), probing.summaries.items.len);
    try std.testing.expect(probing.summaries.items[0].has_managed_children);
}

test "session discovery accepts the usage recovery name" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var state = try testDurableState(alloc, "usage-recovery", ctx.workspace);
    defer state.deinit(alloc);
    var writable = try ctx.store.startWritableSession(alloc, state);
    writable.deinit(alloc);

    var listed = try ctx.store.list(alloc);
    defer freeSummaries(alloc, &listed);
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings(state.id, listed.items[0].id);

    var inspection = try ctx.store.inspectForDoctorBounded(alloc, 1);
    defer inspection.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), inspection.inspected_count);

    var resumed = try ctx.store.resumeLatestByDiscovery(
        alloc,
        ctx.workspace,
        .{},
    );
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings(state.id, resumed.state.id);
}

test "workspace list and latest filter by workspace without changing global results" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-b");
    const workspace_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-b");
    defer alloc.free(workspace_b);

    try writeSummaryFixture(alloc, ctx.store, "workspace-a-older", ctx.workspace, 20, 0);
    try writeSummaryFixture(alloc, ctx.store, "workspace-a-newer", ctx.workspace, 40, 0);
    try writeSummaryFixture(alloc, ctx.store, "workspace-b-newest", workspace_b, 60, 0);
    try writeSummaryFixture(alloc, ctx.store, "other-workspace", "/other-workspace", 80, 0);

    var global = try ctx.store.list(alloc);
    defer freeSummaries(alloc, &global);
    try std.testing.expectEqual(@as(usize, 4), global.items.len);
    try std.testing.expectEqualStrings("other-workspace", global.items[0].id);
    try std.testing.expectEqualStrings("workspace-b-newest", global.items[1].id);
    var latest_global = try ctx.store.latestReadOnlySummary(alloc);
    defer latest_global.deinit(alloc);
    try std.testing.expectEqualStrings("other-workspace", latest_global.id);

    var workspace_a = try ctx.store.listForWorkspace(alloc);
    defer freeSummaries(alloc, &workspace_a);
    try std.testing.expectEqual(@as(usize, 2), workspace_a.items.len);
    try std.testing.expectEqualStrings("workspace-a-newer", workspace_a.items[0].id);
    try std.testing.expectEqualStrings("workspace-a-older", workspace_a.items[1].id);
    var latest_a = try ctx.store.latestReadOnlyWorkspaceSummary(alloc);
    defer latest_a.deinit(alloc);
    try std.testing.expectEqualStrings("workspace-a-newer", latest_a.id);

    var store_b = try Store.initReadOnlyFromHome(alloc, ctx.home, workspace_b);
    defer store_b.deinit(alloc);
    var workspace_b_list = try store_b.listForWorkspace(alloc);
    defer freeSummaries(alloc, &workspace_b_list);
    try std.testing.expectEqual(@as(usize, 1), workspace_b_list.items.len);
    try std.testing.expectEqualStrings("workspace-b-newest", workspace_b_list.items[0].id);
    var latest_b = try store_b.latestReadOnlyWorkspaceSummary(alloc);
    defer latest_b.deinit(alloc);
    try std.testing.expectEqualStrings("workspace-b-newest", latest_b.id);

    const index_path = try std.fs.path.join(alloc, &.{ ctx.store.sessions_dir, "index.json" });
    defer alloc.free(index_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io_mod.getIo(), index_path, .{}),
    );
}

test "resumable session pages filter before paging and preserve continuation order" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    inline for (0..21) |index| {
        const id = try std.fmt.allocPrint(alloc, "session-{d:0>2}", .{index});
        defer alloc.free(id);
        try writeSummaryFixture(alloc, ctx.store, id, "/tmp/ws", index, 1);
    }
    inline for (.{
        .{ "tie-a", 1000, 1 },
        .{ "tie-b", 1000, 1 },
        .{ "current", 2000, 1 },
        .{ "empty", 1500, 0 },
    }) |fixture| try writeSummaryFixture(alloc, ctx.store, fixture[0], "/tmp/ws", fixture[1], fixture[2]);

    var first = try ctx.store.listResumablePage(alloc, "current", null);
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), first.summaries.items.len);
    try std.testing.expect(first.has_more);
    try std.testing.expectEqualStrings("tie-b", first.summaries.items[0].id);
    try std.testing.expectEqualStrings("tie-a", first.summaries.items[1].id);
    try std.testing.expectEqualStrings("session-20", first.summaries.items[2].id);
    try std.testing.expectEqualStrings("session-13", first.summaries.items[9].id);

    const first_last = first.summaries.items[first.summaries.items.len - 1];
    var second = try ctx.store.listResumablePage(
        alloc,
        "current",
        .{ .updated_at_ms = first_last.updated_at_ms, .id = first_last.id },
    );
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), second.summaries.items.len);
    try std.testing.expect(second.has_more);
    try std.testing.expectEqualStrings("session-12", second.summaries.items[0].id);
    try std.testing.expectEqualStrings("session-03", second.summaries.items[9].id);

    const second_last = second.summaries.items[second.summaries.items.len - 1];
    var third = try ctx.store.listResumablePage(
        alloc,
        "current",
        .{ .updated_at_ms = second_last.updated_at_ms, .id = second_last.id },
    );
    defer third.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), third.summaries.items.len);
    try std.testing.expect(!third.has_more);
    try std.testing.expectEqualStrings("session-02", third.summaries.items[0].id);
    try std.testing.expectEqualStrings("session-00", third.summaries.items[2].id);
}

test "workspace resumable pages filter workspace before paging and preserve continuation" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-b");
    const workspace_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-b");
    defer alloc.free(workspace_b);

    inline for (0..12) |index| {
        const id = try std.fmt.allocPrint(alloc, "workspace-b-{d:0>2}", .{index});
        defer alloc.free(id);
        try writeSummaryFixture(alloc, ctx.store, id, workspace_b, 1000 + @as(i64, @intCast(index)), 1);
    }
    inline for (0..11) |index| {
        const id = try std.fmt.allocPrint(alloc, "workspace-a-{d:0>2}", .{index});
        defer alloc.free(id);
        try writeSummaryFixture(alloc, ctx.store, id, ctx.workspace, 100 + @as(i64, @intCast(index)), 1);
    }
    try writeSummaryFixture(alloc, ctx.store, "workspace-a-current", ctx.workspace, 2000, 1);
    try writeSummaryFixture(alloc, ctx.store, "workspace-a-empty", ctx.workspace, 1500, 0);
    try writeSummaryFixture(alloc, ctx.store, "other-workspace", "/other-workspace", 1600, 1);

    var first = try ctx.store.listResumableWorkspacePage(alloc, "workspace-a-current", null);
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 10), first.summaries.items.len);
    try std.testing.expect(first.has_more);
    try std.testing.expectEqualStrings("workspace-a-10", first.summaries.items[0].id);
    try std.testing.expectEqualStrings("workspace-a-01", first.summaries.items[9].id);
    for (first.summaries.items) |summary| {
        try std.testing.expectEqualStrings(ctx.workspace, summary.workspace_root.?);
    }

    const first_last = first.summaries.items[first.summaries.items.len - 1];
    var second = try ctx.store.listResumableWorkspacePage(
        alloc,
        "workspace-a-current",
        .{ .updated_at_ms = first_last.updated_at_ms, .id = first_last.id },
    );
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), second.summaries.items.len);
    try std.testing.expect(!second.has_more);
    try std.testing.expectEqualStrings("workspace-a-00", second.summaries.items[0].id);
}

test "invalid/corrupt record skipping" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const trace_path = try std.fs.path.join(alloc, &.{ ctx.home, "telemetry.jsonl" });
    defer alloc.free(trace_path);
    telemetry.configure(.{ .enabled = false });
    defer telemetry.configure(.{});
    telemetry.setLogPath(trace_path);
    defer telemetry.setLogPath("");
    for ([_][]const u8{ "broken", "unsupported" }, [_][]const u8{ "{\"schema_version\":4,", "{\"schema_version\":99,\"id\":\"unsupported\"}" }) |id, bytes| {
        const path = try writeSessionFixture(alloc, ctx.store, id, bytes);
        alloc.free(path);
    }
    try writeSummaryFixture(alloc, ctx.store, "valid", "/workspace", 9, 0);
    var page = try ctx.store.listSessionPage(alloc, .all_workspaces, null, 10);
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), page.summaries.items.len);
    try std.testing.expectEqual(@as(usize, 2), page.skipped_invalid);
    var listed = try ctx.store.list(alloc);
    defer freeSummaries(alloc, &listed);
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("valid", listed.items[0].id);
    var latest = try ctx.store.latestReadOnlySummary(alloc);
    defer latest.deinit(alloc);
    try std.testing.expectEqualStrings("valid", latest.id);
    telemetry.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "\"type\":\"log\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "{\"schema_version\":4,") == null);
    try std.testing.expect(std.mem.find(u8, trace, ctx.home) == null);
}

test "workspace latest distinguishes corrupt-only storage from no saved sessions" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const path = try writeSessionFixture(
        alloc,
        ctx.store,
        "broken-only",
        "{\"schema_version\":4,",
    );
    defer alloc.free(path);

    try std.testing.expectError(
        error.NoReadableSessions,
        ctx.store.latestReadOnlyWorkspaceSummary(alloc),
    );
}

test "missing session ID error and unsupported schema error" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try std.testing.expectError(
        error.SessionNotFound,
        ctx.store.loadReadOnlyDetail(alloc, "missing", .{}),
    );
    const path = try writeSessionFixture(alloc, ctx.store, "unsupported", "{\"schema_version\":99,\"id\":\"unsupported\"}");
    defer alloc.free(path);
    try std.testing.expectError(
        error.UnsupportedSessionSchema,
        ctx.store.loadReadOnlyDetail(alloc, "unsupported", .{}),
    );
    const bad = try writeSessionFixture(alloc, ctx.store, "bad", "{");
    defer alloc.free(bad);
    try std.testing.expectError(
        error.InvalidSessionFormat,
        ctx.store.loadReadOnlyDetail(alloc, "bad", .{}),
    );
}

test "list propagates OOM and access errors" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try writeSummaryFixture(alloc, ctx.store, "valid", "/workspace", 2, 0);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ctx.store.list(failing.allocator()));
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX file permission denial is unavailable");

    try writeSummaryFixture(alloc, ctx.store, "blocked", "/workspace", 3, 0);
    const blocked = try sessionJsonPath(alloc, ctx.store.sessions_dir, "blocked");
    defer alloc.free(blocked);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, .fromMode(0), .{});
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, io_mod.private_file_permissions, .{}) catch {};
    if (ctx.store.list(alloc)) |items| {
        var mutable_items = items;
        freeSummaries(alloc, &mutable_items);
        return test_tier.skip(.platform_unsupported, "the current user bypasses file permission denial");
    } else |err| switch (err) {
        error.AccessDenied => {},
        else => return err,
    }
}

test "writable last preserves unidentified data without blocking a healthy session" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "local", ctx.workspace, 1, "saved");
    try ctx.store.canonical_root.sessions.?.dir.createDir(std.testing.io, "empty", io_mod.private_dir_permissions);
    try ctx.store.canonical_root.sessions.?.dir.createDir(std.testing.io, "lock-only", io_mod.private_dir_permissions);
    try writeFixtureEntry(alloc, ctx.store, "lock-only", "session.lock", "");
    {
        var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings("local", resumed.active_id);
    }
    try writeFixtureEntry(alloc, ctx.store, "lock-only", "events.jsonl", "unidentified saved data\n");
    var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("local", resumed.active_id);
    const retained = try readFixtureFile(alloc, ctx.store, "lock-only", "events.jsonl", 1024);
    defer alloc.free(retained);
    try std.testing.expectEqualStrings("unidentified saved data\n", retained);
}

test "writable last preserves incomplete creation and exact resume diagnostics" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]struct { metadata: bool, temporary: bool }{
        .{ .metadata = false, .temporary = true },
        .{ .metadata = true, .temporary = false },
        .{ .metadata = true, .temporary = true },
    }) |shape| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var ctx = try initTempStore(alloc, &tmp);
        defer ctx.deinit(alloc);
        try createHistoryPageFixture(alloc, ctx.store, "healthy", ctx.workspace, 1, "saved");
        try ctx.store.canonical_root.sessions.?.dir.createDir(std.testing.io, "failed-start", io_mod.private_dir_permissions);
        var incomplete_dir = try ctx.store.openSessionDir("failed-start");
        defer incomplete_dir.close();
        const lock_file = try incomplete_dir.dir.createFile(std.testing.io, "session.lock", .{ .permissions = io_mod.private_file_permissions });
        lock_file.close(std.testing.io);
        const temp_name = ".session.json.tmp.0123456789abcdef0123456789abcdef";
        if (shape.temporary) try writeFixtureEntry(alloc, ctx.store, "failed-start", temp_name, "partial metadata");
        if (shape.metadata) {
            var healthy_dir = try ctx.store.openSessionDir("healthy");
            defer healthy_dir.close();
            var decoded = (try session_log.readConversationMetadata(alloc, &healthy_dir)).?;
            defer decoded.deinit();
            var metadata = decoded.value;
            metadata.id = "failed-start";
            const bytes = try session_codec.encodeSessionMetadata(alloc, metadata);
            defer alloc.free(bytes);
            try writeFixtureEntry(alloc, ctx.store, "failed-start", "session.json", bytes);
        }
        const retained_name = if (shape.metadata) "session.json" else temp_name;
        const before = try readFixtureFile(alloc, ctx.store, "failed-start", retained_name, 4096);
        defer alloc.free(before);
        {
            var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
            defer resumed.deinit(alloc);
            try std.testing.expectEqualStrings("healthy", resumed.active_id);
            try std.testing.expectEqualStrings("saved-0", resumed.state.history[0].assistant.user.text);
        }
        const retained = try readFixtureFile(alloc, ctx.store, "failed-start", retained_name, 4096);
        defer alloc.free(retained);
        try std.testing.expectEqualStrings(before, retained);
        if (ctx.store.resumeForWrite(alloc, "failed-start")) |value| {
            var loaded = value;
            loaded.deinit(alloc);
            return error.IncompleteSessionWasResumed;
        } else |err| try std.testing.expect(err == error.FileNotFound or err == error.SessionNotFound);
        try writeFixtureEntry(alloc, ctx.store, "failed-start", "permissions.json", "{}");
        var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings("healthy", resumed.active_id);
        const controls = try readFixtureFile(alloc, ctx.store, "failed-start", "permissions.json", 1024);
        defer alloc.free(controls);
        try std.testing.expectEqualStrings("{}", controls);
    }
}

test "writable last excludes newer child metadata" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "parent", ctx.workspace, 1, "parent");
    try createHistoryPageFixture(alloc, ctx.store, "child", ctx.workspace, 1, "child");
    var dir = try ctx.store.openSessionDir("child");
    defer dir.close();
    var decoded = (try session_log.readConversationMetadata(alloc, &dir)).?;
    defer decoded.deinit();
    var metadata = decoded.value;
    metadata.subagent_child = true;
    metadata.updated_at_ms = std.math.maxInt(i64) - 1;
    const bytes = try session_codec.encodeSessionMetadata(alloc, metadata);
    defer alloc.free(bytes);
    try writeFixtureEntry(alloc, ctx.store, "child", "session.json", bytes);
    var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("parent", resumed.active_id);
}

test "writable last ignores unrelated conversation history" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "local", ctx.workspace, 1, "local-turn");
    var foreign_state = try testDurableState(alloc, "foreign", "/foreign-workspace");
    defer foreign_state.deinit(alloc);
    var foreign = try ctx.store.startWritableSession(alloc, foreign_state);
    foreign.deinit(alloc);
    var foreign_dir = try ctx.store.openSessionDir("foreign");
    defer foreign_dir.close();
    var metadata = (try session_log.readConversationMetadata(alloc, &foreign_dir)).?;
    defer metadata.deinit();
    try std.testing.expectEqualStrings("/foreign-workspace", metadata.value.workspace_root);
    try writeFixtureEntry(alloc, ctx.store, "foreign", "events.jsonl", "unreadable foreign history\n");

    var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("local", resumed.active_id);
    try std.testing.expectEqualStrings("local-turn-0", resumed.state.history[0].assistant.user.text);
    const unchanged = try readFixtureFile(alloc, ctx.store, "foreign", "events.jsonl", 1024);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("unreadable foreign history\n", unchanged);
}

test "writable last only inspects the history needed for ranking" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "older-prefix", ctx.workspace, 1, "older");
    const prefix = try readFixtureFile(alloc, ctx.store, "older-prefix", "events.jsonl", 64 * 1024);
    defer alloc.free(prefix);
    const with_suffix = try std.mem.concat(alloc, u8, &.{ prefix, "unreadable suffix\n" });
    defer alloc.free(with_suffix);
    try writeFixtureEntry(alloc, ctx.store, "older-prefix", "events.jsonl", with_suffix);
    var selected = try testDurableState(alloc, "newest", ctx.workspace);
    defer selected.deinit(alloc);
    selected.updated_at_ms = std.math.maxInt(i64);
    var writable = try ctx.store.startWritableSession(alloc, selected);
    writable.deinit(alloc);

    var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings("newest", resumed.active_id);
    const unchanged = try readFixtureFile(alloc, ctx.store, "older-prefix", "events.jsonl", 64 * 1024);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(with_suffix, unchanged);
}

test "writable last preserves conversation recency and allocation cleanup" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const user = session_event.testFrame(1, 20, "\"user\":{\"text\":\"unfinished\"}");
    const checkpoint = session_event.testFrame(2, 21, "\"context_checkpoint\":{\"covers_through_seq\":1,\"summary\":\"saved context\"}");
    for ([_][]const u8{ "empty", "unfinished", "completed", "checkpoint" }) |id| {
        try createHistoryPageFixture(alloc, ctx.store, id, ctx.workspace, if (std.mem.eql(u8, id, "completed")) 1 else 0, "turn");
        if (std.mem.eql(u8, id, "unfinished")) try writeFixtureEntry(alloc, ctx.store, id, "events.jsonl", user);
        if (std.mem.eql(u8, id, "checkpoint")) try writeFixtureEntry(alloc, ctx.store, id, "events.jsonl", user ++ checkpoint);
        var dir = try ctx.store.openSessionDir(id);
        defer dir.close();
        var reference = try classifyReadOnlyCandidate(alloc, &dir, id);
        defer reference.deinit(alloc);
        var candidate = (try ctx.store.resolveWritableCandidate(alloc, id, ctx.workspace)).?;
        defer candidate.deinit(alloc);
        try std.testing.expectEqual(reference.summary.updated_at_ms, candidate.updated_at_ms);
        try std.testing.expectEqualStrings(reference.summary.workspace_root.?, candidate.workspace_root);
        var metadata = (try session_log.readConversationMetadata(alloc, &dir)).?;
        defer metadata.deinit();
        try std.testing.checkAllAllocationFailures(alloc, struct {
            fn check(a: Allocator, d: *io_mod.VerifiedDir, m: session_codec.SessionMetadata) !void {
                var value = try discovery.writable_conversation_candidate(a, d, m.id, m, m.workspace_root);
                defer value.deinit(a);
            }
        }.check, .{ &dir, metadata.value });
    }
}

test "last selector skips empty sessions that writable last still ranks" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var empty = try testDurableState(alloc, "newest-empty", ctx.workspace);
    defer empty.deinit(alloc);
    empty.updated_at_ms = std.math.maxInt(i64);
    var writable = try ctx.store.startWritableSession(alloc, empty);
    writable.deinit(alloc);
    try std.testing.expectError(error.NoSavedSessions, ctx.store.selectLastSessionId(alloc));

    try createHistoryPageFixture(alloc, ctx.store, "older-completed", ctx.workspace, 1, "turn");
    const selected = try ctx.store.selectLastSessionId(alloc);
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("older-completed", selected);
    {
        var resumed = try ctx.store.resumeTargetForWrite(alloc, .last, ctx.workspace, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings("newest-empty", resumed.active_id);
    }

    // A saved Dream report is durable work without any root turn.
    var session_dir = try ctx.store.openSessionDir("newest-empty");
    defer session_dir.close();
    try session_dir.dir.createDir(io_mod.getIo(), "dream", io_mod.private_dir_permissions);
    try session_dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "dream/run.json", .data = "{}" });
    const retained = try ctx.store.selectLastSessionId(alloc);
    defer alloc.free(retained);
    try std.testing.expectEqualStrings("newest-empty", retained);
}

test "writable last returns busy for the selected target" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    var older = try testDurableState(alloc, "older-available", ctx.workspace);
    defer older.deinit(alloc);
    older.updated_at_ms = 100;
    var older_writable = try ctx.store.startWritableSession(alloc, older);
    older_writable.deinit(alloc);

    var selected = try testDurableState(alloc, "newer-busy", ctx.workspace);
    defer selected.deinit(alloc);
    selected.updated_at_ms = 200;
    var selected_writable = try ctx.store.startWritableSession(alloc, selected);
    selected_writable.deinit(alloc);

    var selected_dir = try ctx.store.openSessionDir(selected.id);
    defer selected_dir.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(
        &selected_dir,
        "session.lock",
        2000,
    );
    defer lock.release();

    try std.testing.expectError(
        error.SessionBusy,
        ctx.store.resumeTargetForWrite(
            alloc,
            .last,
            ctx.workspace,
            .{ .log = .{ .session_lock_deadline_ms = 0 } },
        ),
    );
}

test "empty home read only operations create nothing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var store = try Store.initReadOnlyFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    var summaries = try store.list(alloc);
    defer freeSummaries(alloc, &summaries);
    try std.testing.expectEqual(@as(usize, 0), summaries.items.len);
    try std.testing.expectError(
        error.NoSavedSessions,
        store.latestReadOnlySummary(alloc),
    );
    try std.testing.expectError(error.SessionNotFound, store.loadReadOnly(alloc, "missing"));

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io_mod.getIo(), "home/.reirin", .{}),
    );
}

test "missing home is empty for reads and bootstrapped privately for writes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const missing_home = try std.fs.path.join(alloc, &.{ tmp_root, "missing-home" });
    defer alloc.free(missing_home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var read_only = try Store.initReadOnlyFromHome(alloc, missing_home, workspace);
    defer read_only.deinit(alloc);
    var empty = try read_only.list(alloc);
    defer freeSummaries(alloc, &empty);
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io_mod.getIo(), missing_home, .{}),
    );

    var writable = try Store.initFromHome(alloc, missing_home, workspace);
    defer writable.deinit(alloc);
    var home_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), missing_home, .{});
    defer home_dir.close(io_mod.getIo());
    const home_stat = try home_dir.stat(io_mod.getIo());
    try std.testing.expectEqual(std.Io.File.Kind.directory, home_stat.kind);
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o700), home_stat.permissions.toMode() & 0o777);
    const sessions_path = try std.fs.path.join(alloc, &.{ missing_home, ".reirin", "sessions" });
    defer alloc.free(sessions_path);
    try std.Io.Dir.accessAbsolute(io_mod.getIo(), sessions_path, .{});
}

test "first write traces and maps shared layout failure" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX directory permission denial is unavailable");
    // Root bypasses directory permission bits, so the read-only home cannot deny the layout.
    if (std.c.geteuid() == 0) return test_tier.skip(.platform_unsupported, "root bypasses directory permission denial");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const trace_path = try std.fs.path.join(alloc, &.{ tmp_root, "telemetry.jsonl" });
    defer alloc.free(trace_path);
    telemetry.configure(.{ .enabled = false });
    defer telemetry.configure(.{});
    telemetry.setLogPath(trace_path);
    defer telemetry.setLogPath("");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const home_z = try alloc.dupeZ(u8, home);
    defer alloc.free(home_z);
    if (std.c.chmod(home_z.ptr, 0o500) != 0) return error.TestUnexpectedResult;
    defer _ = std.c.chmod(home_z.ptr, 0o700);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    if (Store.initFromHome(alloc, home, workspace)) |unexpected| {
        var store = unexpected;
        store.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.DurableLayoutFailed, err);

    telemetry.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(
        io_mod.getIo(),
        trace_path,
        .{},
    );
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"writable_layout_failed\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, home) == null);
    try std.testing.expect(std.mem.find(u8, trace, workspace) == null);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io_mod.getIo(), "home/.reirin", .{}),
    );
}

test "first write creates only the private session layout" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);

    var store = try Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    var state = try testDurableState(alloc, "first-write", workspace);
    defer state.deinit(alloc);
    var writable = try store.startWritableSession(alloc, state);
    defer writable.deinit(alloc);

    var home_dir = try std.Io.Dir.openDirAbsolute(
        io_mod.getIo(),
        home,
        .{ .iterate = true },
    );
    defer home_dir.close(io_mod.getIo());
    var home_iter = home_dir.iterate();
    const durable_entry = (try home_iter.next(io_mod.getIo())) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(".reirin", durable_entry.name);
    try std.testing.expect((try home_iter.next(io_mod.getIo())) == null);

    var durable_dir = try home_dir.openDir(io_mod.getIo(), ".reirin", .{
        .iterate = true,
    });
    defer durable_dir.close(io_mod.getIo());
    const durable_stat = try durable_dir.stat(io_mod.getIo());
    if (builtin.os.tag != .windows) try std.testing.expectEqual(
        @as(u64, 0o700),
        durable_stat.permissions.toMode() & 0o777,
    );
    var durable_iter = durable_dir.iterate();
    const sessions_entry = (try durable_iter.next(io_mod.getIo())) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("sessions", sessions_entry.name);
    try std.testing.expect((try durable_iter.next(io_mod.getIo())) == null);

    var sessions_dir = try durable_dir.openDir(
        io_mod.getIo(),
        "sessions",
        .{ .iterate = true },
    );
    defer sessions_dir.close(io_mod.getIo());
    const sessions_stat = try sessions_dir.stat(io_mod.getIo());
    if (builtin.os.tag != .windows) try std.testing.expectEqual(
        @as(u64, 0o700),
        sessions_stat.permissions.toMode() & 0o777,
    );
    var sessions_iter = sessions_dir.iterate();
    const session_entry = (try sessions_iter.next(io_mod.getIo())) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(state.id, session_entry.name);
    try std.testing.expect((try sessions_iter.next(io_mod.getIo())) == null);
}

test "explicit conversation resume rebinds workspace" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-a");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace-b");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-a");
    defer alloc.free(workspace_a);
    const workspace_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace-b");
    defer alloc.free(workspace_b);

    var source = try Store.initFromHome(alloc, home, workspace_a);
    var state = try testDurableState(alloc, "rebind-target", workspace_a);
    defer state.deinit(alloc);
    var created = try source.startWritableSession(alloc, state);
    created.deinit(alloc);
    source.deinit(alloc);

    var target = try Store.initFromHome(alloc, home, workspace_b);
    defer target.deinit(alloc);
    var resumed = try target.resumeForWrite(alloc, state.id);
    try std.testing.expectEqualStrings(workspace_b, resumed.state.workspace_root);
    try std.testing.expectEqualStrings(workspace_a, resumed.state.origin_workspace_root);
    resumed.deinit(alloc);

    var reopened = try target.loadReadOnly(alloc, state.id);
    defer reopened.deinit(alloc);
    try std.testing.expectEqualStrings(workspace_b, reopened.workspace_root);
    try std.testing.expectEqualStrings(workspace_a, reopened.origin_workspace_root);
}

test "history page validates request input before replay" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);

    try std.testing.expectError(error.InvalidSessionId, ctx.store.loadHistoryPage(alloc, "../unsafe", null, 1));
    try std.testing.expectError(error.InvalidHistoryPageLimit, ctx.store.loadHistoryPage(alloc, "missing", null, 0));
    try std.testing.expectError(error.InvalidHistoryPageLimit, ctx.store.loadHistoryPage(alloc, "missing", null, 101));
    try std.testing.expectError(error.InvalidHistoryPageCursor, ctx.store.loadHistoryPage(alloc, "missing", "v2:missing:1:0", 1));
    const oversized: [513]u8 = @splat('0');
    try std.testing.expectError(error.InvalidHistoryPageCursor, ctx.store.loadHistoryPage(alloc, "missing", &oversized, 1));
}

test "history page returns bounded chronological pages from one snapshot" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-pages", ctx.workspace, 5, "turn");

    var newest = try ctx.store.loadHistoryPage(alloc, "history-pages", null, 2);
    defer newest.deinit(alloc);
    try expectHistoryPagePrompts(newest, &.{ "turn-3", "turn-4" });
    const newest_cursor = newest.next_cursor orelse return error.TestExpectedEqual;
    const newest_snapshot = try parseConversationHistoryPageCursor(newest_cursor);
    try std.testing.expectEqual(@as(usize, 5), newest.history_len);

    var middle = try ctx.store.loadHistoryPage(alloc, "history-pages", newest_cursor, 2);
    defer middle.deinit(alloc);
    try expectHistoryPagePrompts(middle, &.{ "turn-1", "turn-2" });
    try std.testing.expectEqual(newest.revision_ms, middle.revision_ms);
    try std.testing.expectEqual(newest.history_len, middle.history_len);
    const middle_cursor = middle.next_cursor orelse return error.TestExpectedEqual;
    const middle_snapshot = try parseConversationHistoryPageCursor(middle_cursor);
    try std.testing.expectEqualSlices(u8, newest_snapshot.session_id, middle_snapshot.session_id);
    try std.testing.expectEqual(newest_snapshot.history_len, middle_snapshot.history_len);

    var oldest = try ctx.store.loadHistoryPage(alloc, "history-pages", middle_cursor, 2);
    defer oldest.deinit(alloc);
    try expectHistoryPagePrompts(oldest, &.{"turn-0"});
    try std.testing.expect(oldest.next_cursor == null);
}

test "history pages share root offsets across request allocators and store copies" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "indexed-pages", ctx.workspace, 4, "turn");
    const copied_store = ctx.store;
    var cursor: []u8 = undefined;
    {
        var request = std.heap.ArenaAllocator.init(alloc);
        defer request.deinit();
        var page = try ctx.store.loadHistoryPage(request.allocator(), "indexed-pages", null, 2);
        defer page.deinit(request.allocator());
        try expectHistoryPagePrompts(page, &.{ "turn-2", "turn-3" });
        cursor = try alloc.dupe(u8, page.next_cursor.?);
    }
    defer alloc.free(cursor);
    var page = try copied_store.loadHistoryPage(alloc, "indexed-pages", cursor, 2);
    defer page.deinit(alloc);
    try expectHistoryPagePrompts(page, &.{ "turn-0", "turn-1" });
}

test "history index follows equal length tree branches and retains pinned generations" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var initial = try testDurableState(alloc, "indexed-tree", ctx.workspace);
    defer initial.deinit(alloc);
    var writer = try ctx.store.startWritableSession(alloc, initial);
    defer writer.deinit(alloc);
    try sessionTreeAppend(alloc, &writer, "A", "answer A");
    try sessionTreeAppend(alloc, &writer, "B", "answer B");
    {
        var selected = try ctx.store.navigateTree(alloc, &writer, 2);
        defer selected.deinit(alloc);
    }
    try sessionTreeAppend(alloc, &writer, "C", "answer C");
    var branch_c = try ctx.store.loadHistoryPage(alloc, initial.id, null, 1);
    defer branch_c.deinit(alloc);
    try expectHistoryPagePrompts(branch_c, &.{"C"});
    const cache = ctx.store.canonical_root.history_cache.?;
    {
        var selected = try ctx.store.navigateTree(alloc, &writer, 5);
        defer selected.deinit(alloc);
    }
    try std.testing.expectError(error.StaleHistoryPageCursor, ctx.store.loadHistoryPage(alloc, initial.id, branch_c.next_cursor.?, 1));
    var branch_b = try ctx.store.loadHistoryPage(alloc, initial.id, null, 1);
    defer branch_b.deinit(alloc);
    try expectHistoryPagePrompts(branch_b, &.{"B"});
    try std.testing.expectEqual(branch_c.history_len, branch_b.history_len);
    // Generation cleanup may unlink this descriptor, but never edits its bytes.
    var pinned = try cache.open(alloc, &writer.log.dir, initial.id);
    defer pinned.deinit();
    for (0..3) |_| try writer.setTreeLabel(alloc, 2, "retain pinned history");
    const page = try pinned.loadRange(alloc, 1, 2);
    defer session.freeHistoryTurnSlice(alloc, page);
    try std.testing.expectEqualStrings("B", page[0].assistant.user.text);
}

test "conversation history cursor remains stable across append" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(
        alloc,
        ctx.store,
        "history-append-stable",
        ctx.workspace,
        4,
        "base",
    );
    var initial = try ctx.store.loadHistoryPage(
        alloc,
        "history-append-stable",
        null,
        2,
    );
    defer initial.deinit(alloc);
    const cursor = initial.next_cursor.?;
    {
        var writable = try ctx.store.resumeForWrite(alloc, "history-append-stable");
        defer writable.deinit(alloc);
        const turn = try session.makeAssistantTurn(alloc, "later", "saved response");
        defer session.freeHistoryTurn(alloc, turn);
        _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = turn,
        } }, 30);
    }
    var older = try ctx.store.loadHistoryPage(
        alloc,
        "history-append-stable",
        cursor,
        2,
    );
    defer older.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), older.history_len);
    try expectHistoryPagePrompts(older, &.{ "base-0", "base-1" });
}

test "history pages expose per-turn provenance through replacement checkpoint and compaction" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(
        alloc,
        ctx.store,
        "history-provenance-pages",
        ctx.workspace,
        0,
        "unused",
    );
    const history = try makeTaggedHistoryPageTurns(alloc, 5, "work");
    defer session.freeHistoryTurnSlice(alloc, history);
    try replaceHistoryPageTurnsFixture(
        alloc,
        ctx.store,
        "history-provenance-pages",
        20,
        history,
    );

    var newest = try ctx.store.loadHistoryPage(
        alloc,
        "history-provenance-pages",
        null,
        2,
    );
    defer newest.deinit(alloc);
    try std.testing.expectEqualStrings(
        "work-3",
        newest.turns[0].assistant.user.work_id.?,
    );
    try std.testing.expectEqualStrings(
        "work-4",
        newest.turns[1].assistant.user.work_id.?,
    );
    var older = try ctx.store.loadHistoryPage(
        alloc,
        "history-provenance-pages",
        newest.next_cursor.?,
        2,
    );
    defer older.deinit(alloc);
    try std.testing.expectEqualStrings(
        "work-1",
        older.turns[0].assistant.user.work_id.?,
    );
    try std.testing.expectEqualStrings(
        "work-2",
        older.turns[1].assistant.user.work_id.?,
    );

    var writable = try ctx.store.resumeForWrite(alloc, "history-provenance-pages");
    var writable_owned = true;
    defer if (writable_owned) writable.deinit(alloc);
    _ = try writable.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .fast_mode = true } },
        30,
    );
    writable.deinit(alloc);
    writable_owned = false;

    var reloaded = try ctx.store.loadReadOnly(alloc, "history-provenance-pages");
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), reloaded.history.len);
    try std.testing.expectEqualStrings("work-4", reloaded.last_subagent_work_id.?);
    for (reloaded.history, 0..) |turn, index| {
        const expected = try std.fmt.allocPrint(alloc, "work-{d}", .{index});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(
            expected,
            turn.assistant.user.work_id.?,
        );
    }

    const direct_turn = try session.makeAssistantTurn(
        alloc,
        "direct human resume",
        "direct reply",
    );
    defer session.freeHistoryTurn(alloc, direct_turn);
    {
        var direct = try ctx.store.resumeForWrite(alloc, "history-provenance-pages");
        defer direct.deinit(alloc);
        _ = try direct.appendEvent(
            alloc,
            .{ .history_turn_committed = .{
                .conversation_language = .literal("en"),
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .turn = direct_turn,
            } },
            40,
        );
    }
    var direct_reloaded = try ctx.store.loadReadOnly(
        alloc,
        "history-provenance-pages",
    );
    defer direct_reloaded.deinit(alloc);
    try std.testing.expectEqualStrings(
        "work-0",
        direct_reloaded.history[0].assistant.user.work_id.?,
    );
    try std.testing.expect(
        direct_reloaded.history[5].assistant.user.work_id == null,
    );
    try std.testing.expectEqualStrings(
        "work-4",
        direct_reloaded.last_subagent_work_id.?,
    );
}

test "history page cursor rejects another session and malformed encodings" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-one", ctx.workspace, 2, "one");
    try createHistoryPageFixture(alloc, ctx.store, "history-two", ctx.workspace, 2, "two");
    var page = try ctx.store.loadHistoryPage(alloc, "history-one", null, 1);
    defer page.deinit(alloc);
    const cursor = page.next_cursor orelse return error.TestExpectedEqual;
    try std.testing.expectError(error.InvalidHistoryPageCursor, ctx.store.loadHistoryPage(alloc, "history-two", cursor, 1));
    inline for (.{ "", "v2:history-one:2:1", "v3:history-one:2:3", "v3:history-one:2:1:extra", "v3:history-one:999999999999999999999999999999999999999:1", "v4:x:history-one:2:1", "v3:../escape:2:1" }) |bad| {
        try std.testing.expectError(error.InvalidHistoryPageCursor, ctx.store.loadHistoryPage(alloc, "history-one", bad, 1));
    }
}

test "history page handles an empty session" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-empty", ctx.workspace, 0, "none");
    var empty = try ctx.store.loadHistoryPage(alloc, "history-empty", null, 100);
    defer empty.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty.turns.len);
    try std.testing.expect(empty.next_cursor == null);
}

test "history page maps missing unsafe unavailable unsupported and corrupt sessions distinctly" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try std.testing.expectError(error.SessionNotFound, ctx.store.loadHistoryPage(alloc, "missing-history-page", null, 1));

    try tmp.dir.createDirPath(io_mod.getIo(), "empty-home");
    const empty_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "empty-home");
    defer alloc.free(empty_home);
    var empty_store = try Store.initReadOnlyFromHome(alloc, empty_home, ctx.workspace);
    defer empty_store.deinit(alloc);
    try std.testing.expectError(error.SessionNotFound, empty_store.loadHistoryPage(alloc, "missing-history-page", null, 1));

    const unsupported = try writeSessionFixture(
        alloc,
        ctx.store,
        "history-unsupported",
        "{\"schema_version\":99,\"id\":\"history-unsupported\"}",
    );
    defer alloc.free(unsupported);
    try std.testing.expectError(error.UnsupportedSessionFormat, ctx.store.loadHistoryPage(alloc, "history-unsupported", null, 1));

    const corrupt = try writeSessionFixture(alloc, ctx.store, "history-corrupt", "{");
    defer alloc.free(corrupt);
    try std.testing.expectError(error.CorruptSession, ctx.store.loadHistoryPage(alloc, "history-corrupt", null, 1));

    try tmp.dir.createDirPath(io_mod.getIo(), "outside-history-session");
    tmp.dir.symLink(
        io_mod.getIo(),
        "../../../outside-history-session",
        "home/.reirin/sessions/history-unsafe",
        .{ .is_directory = true },
    ) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };
    try std.testing.expectError(error.SessionPathUnsafe, ctx.store.loadHistoryPage(alloc, "history-unsafe", null, 1));

    // Windows has no POSIX unreadable-directory mode, and root bypasses it.
    // Every platform-independent check above has already run.
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX directory permission denial is unavailable");
    if (std.c.geteuid() == 0) return test_tier.skip(.platform_unsupported, "root bypasses directory permission denial");
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), ctx.store.sessions_dir, .fromMode(0), .{});
    var restore_sessions_permissions = true;
    defer if (restore_sessions_permissions) {
        std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), ctx.store.sessions_dir, io_mod.private_dir_permissions, .{}) catch {};
    };
    try std.testing.expectError(error.SessionStoreUnavailable, ctx.store.loadHistoryPage(alloc, "history-corrupt", null, 1));
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), ctx.store.sessions_dir, io_mod.private_dir_permissions, .{});
    restore_sessions_permissions = false;
}

test "history page covers less than exactly and more than one page" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-sizes", ctx.workspace, 3, "size");

    for ([_]struct { limit: usize, expected: []const []const u8, has_more: bool }{
        .{ .limit = 4, .expected = &.{ "size-0", "size-1", "size-2" }, .has_more = false },
        .{ .limit = 3, .expected = &.{ "size-0", "size-1", "size-2" }, .has_more = false },
        .{ .limit = 2, .expected = &.{ "size-1", "size-2" }, .has_more = true },
    }) |case| {
        var page = try ctx.store.loadHistoryPage(alloc, "history-sizes", null, case.limit);
        defer page.deinit(alloc);
        try expectHistoryPagePrompts(page, case.expected);
        try std.testing.expectEqual(case.has_more, page.next_cursor != null);
    }
}

test "history page preserves specialized canonical turns and deep-copy ownership" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-specialized", ctx.workspace, 0, "none");

    var calls = [_]session.ToolCall{.{
        .id = "call-1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"unicode-λ\"}",
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("tool output"),
        .output_handle = @constCast("result-call-1.txt"),
        .preview = @constCast("tool output"),
        .output_bytes = 11,
        .stored_output_bytes = 11,
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .assistant = @constCast("using tool"),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const turns = [_]session.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("specialized") },
            .assistant = @constCast("assistant λ"),
            .execution = .{ .tool_steps = &steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("background") },
            .assistant = @constCast("historical command"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("interrupted") },
            .assistant = @constCast("partial"),
            .tool_call = .{ .id = "call-2", .name = "shell", .arguments_json = "{}" },
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("compacted λ"),
            .removed_turn_count = 7,
            .compaction_count = 2,
        } },
    };
    try replaceHistoryPageTurnsFixture(alloc, ctx.store, "history-specialized", 30, &turns);

    var first = try ctx.store.loadHistoryPage(alloc, "history-specialized", null, 4);
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), first.turns.len);
    try std.testing.expectEqualStrings("tool output", first.turns[0].assistant.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings("historical command", first.turns[1].assistant.assistant);
    try std.testing.expectEqualStrings("partial", first.turns[2].interrupted.assistant.?);
    first.turns[0].assistant.assistant[0] = 'X';

    var second = try ctx.store.loadHistoryPage(alloc, "history-specialized", null, 4);
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings("assistant λ", second.turns[0].assistant.assistant);
}

test "history page read ignores an externally held session lock" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try createHistoryPageFixture(alloc, ctx.store, "history-locked", ctx.workspace, 1, "locked");
    var session_dir = try ctx.store.openSessionDir("history-locked");
    defer session_dir.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&session_dir, "session.lock", 2000);
    defer lock.release();

    var page = try ctx.store.loadHistoryPage(alloc, "history-locked", null, 1);
    defer page.deinit(alloc);
    try expectHistoryPagePrompts(page, &.{"locked-0"});
}

test "conversation visitation releases turns on consumer and allocation failure" {
    try test_tier.requireSlow();
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(backing, &tmp);
    defer ctx.deinit(backing);
    try createHistoryPageFixture(backing, ctx.store, "streamed-history", ctx.workspace, 3, "stream");
    const Visitor = struct {
        tracking: *std.testing.FailingAllocator,
        count: usize = 0,
        retained_bytes: ?usize = null,
        reject: bool = false,

        pub fn append(self: *@This(), turn: session.HistoryTurn) !void {
            if (self.reject) return error.ConsumerFailed;
            const expected = [_][]const u8{ "stream-0", "stream-1", "stream-2" };
            try std.testing.expect(self.count < expected.len);
            try std.testing.expect(turn == .assistant);
            try std.testing.expectEqualStrings(expected[self.count], turn.assistant.user.text);
            const retained = self.tracking.allocated_bytes - self.tracking.freed_bytes;
            if (self.retained_bytes) |first| {
                try std.testing.expectEqual(first, retained);
            } else {
                self.retained_bytes = retained;
            }
            self.count += 1;
        }
    };

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var visitor = Visitor{ .tracking = &probe };
    try ctx.store.visitConversationHistory(probe.allocator(), "streamed-history", &visitor);
    try std.testing.expectEqual(@as(usize, 3), visitor.count);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    var rejected = std.testing.FailingAllocator.init(backing, .{});
    var rejecting = Visitor{ .tracking = &rejected, .reject = true };
    try std.testing.expectError(error.ConsumerFailed, ctx.store.visitConversationHistory(
        rejected.allocator(),
        "streamed-history",
        &rejecting,
    ));
    try std.testing.expectEqual(rejected.allocated_bytes, rejected.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        var partial = Visitor{ .tracking = &failing };
        try std.testing.expectError(error.OutOfMemory, ctx.store.visitConversationHistory(
            failing.allocator(),
            "streamed-history",
            &partial,
        ));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "history page allocation failure sweep frees replay and page ownership" {
    try test_tier.requireSlow();
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(backing, &tmp);
    defer ctx.deinit(backing);
    try createHistoryPageFixture(backing, ctx.store, "history-allocation", ctx.workspace, 3, "allocation");
    const tagged = try makeTaggedHistoryPageTurns(backing, 3, "allocation");
    defer session.freeHistoryTurnSlice(backing, tagged);
    try replaceHistoryPageTurnsFixture(
        backing,
        ctx.store,
        "history-allocation",
        30,
        tagged,
    );

    const cache = ctx.store.canonical_root.history_cache.?;
    for ([_]bool{ false, true }) |warm| {
        cache.revision = null;
        if (warm) {
            var primed = try ctx.store.loadHistoryPage(backing, "history-allocation", null, 2);
            primed.deinit(backing);
        }
        var probe = std.testing.FailingAllocator.init(backing, .{});
        var probe_page = try ctx.store.loadHistoryPage(probe.allocator(), "history-allocation", null, 2);
        probe_page.deinit(probe.allocator());
        const allocation_count = probe.alloc_index;
        try std.testing.expect(allocation_count > 0);

        for (0..allocation_count) |fail_index| {
            // Match the probe's cache state. A cold probe includes index replay
            // allocations that a warm request deliberately no longer performs.
            if (!warm) cache.revision = null;
            var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
            if (ctx.store.loadHistoryPage(failing.allocator(), "history-allocation", null, 2)) |page_value| {
                var page = page_value;
                page.deinit(failing.allocator());
            } else |err| switch (err) {
                error.OutOfMemory, error.SessionStoreUnavailable => {},
                else => return err,
            }
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "recovery copies and rebases checkpoint-only image snapshots" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "source-images");
    try tmp.dir.createDirPath(std.testing.io, "staged-images");
    try tmp.dir.createDirPath(std.testing.io, "target-images");
    const source_images = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "source-images");
    defer alloc.free(source_images);
    const staged_images = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "staged-images");
    defer alloc.free(staged_images);
    const target_images = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target-images");
    defer alloc.free(target_images);
    const image = try image_attachments.captureInlineImageBytes(
        alloc,
        7,
        "image/png",
        "\x89PNG\r\n\x1a\ncheckpoint",
        source_images,
    );
    var images = [_]session.ImageAttachment{image};
    defer core_types.freeImageAttachment(alloc, images[0]);
    var checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("recover"), .images = &images },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };
    var no_history = [_]session.HistoryTurn{};
    try copyRecoveredImageSnapshots(
        alloc,
        &no_history,
        &checkpoint,
        staged_images,
    );
    try std.testing.expectEqualStrings(
        staged_images,
        std.fs.path.dirname(images[0].snapshot_path.?).?,
    );
    var verified = try image_attachments.loadVerifiedSnapshot(alloc, images[0], .{});
    verified.deinit(alloc);
    try rebaseRecoveredImageSnapshots(
        alloc,
        &no_history,
        &checkpoint,
        staged_images,
        target_images,
    );
    try std.testing.expectEqualStrings(
        target_images,
        std.fs.path.dirname(images[0].snapshot_path.?).?,
    );
}

test "recovery checkpoint images resolve on read-only and writable resume" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    var state = try testDurableState(alloc, "checkpoint-images", ctx.workspace);
    defer state.deinit(alloc);
    var writable = try ctx.store.startWritableSession(alloc, state);
    var writable_owned = true;
    defer if (writable_owned) writable.deinit(alloc);
    var temp_dir: ?[]u8 = null;
    const image_dir = try imageSnapshotStorageDir(alloc, ctx.store.sessions_dir, state.id, &temp_dir);
    defer alloc.free(image_dir);
    const image = try image_attachments.captureInlineImageBytes(alloc, 7, "image/png", "\x89PNG\r\n\x1a\ncheckpoint", image_dir);
    defer core_types.freeImageAttachment(alloc, image);
    var images = [_]session.ImageAttachment{image};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("recover"), .images = &images },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 1,
    };
    _ = try writable.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 20);
    writable.deinit(alloc);
    writable_owned = false;
    var detail = try ctx.store.loadReadOnlyDetail(alloc, state.id, .{});
    defer detail.deinit(alloc);
    const restored = detail.state.recovery_checkpoint.?.user.images[0];
    try std.testing.expectEqual(@as(usize, 7), restored.id);
    try std.testing.expectEqualStrings(image.snapshot_path.?, restored.snapshot_path.?);
    var verified = try image_attachments.loadVerifiedSnapshot(alloc, restored, .{});
    defer verified.deinit(alloc);
    var resumed = try ctx.store.resumeTargetForWrite(alloc, .{ .id = state.id }, ctx.workspace, .{});
    defer resumed.deinit(alloc);
    try std.testing.expectEqualStrings(image.snapshot_path.?, resumed.state.recovery_checkpoint.?.user.images[0].snapshot_path.?);
    _ = try resumed.appendEvent(alloc, .{ .recovery_checkpoint_cleared = .{} }, 30);
    try std.Io.Dir.accessAbsolute(std.testing.io, image.snapshot_path.?, .{});
}

test "remembered session IDs are bounded and unambiguous" {
    try std.testing.expectEqualStrings("session-1", try parseRememberedSessionId("session-1\n"));
    for ([_][]const u8{ "", "\n", "../other\n", "session-1", "one\ntwo\n", "one\r\n", " one\n" }) |bytes| {
        try std.testing.expectError(error.InvalidRememberedSession, parseRememberedSessionId(bytes));
    }
    var bytes: [257]u8 = @splat('a');
    bytes[255] = '\n';
    try std.testing.expectEqual(@as(usize, 255), (try parseRememberedSessionId(bytes[0..256])).len);
    try std.testing.expectError(error.InvalidRememberedSession, parseRememberedSessionId(&bytes));
}

test "remembered session selection is private per workspace and read-only lookup creates nothing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try std.testing.expect((try ctx.store.readRememberedSessionId(alloc)) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io_mod.getIo(), "home/.reirin/continue", .{}));
    try ctx.store.rememberSessionId(alloc, "first");
    try ctx.store.rememberSessionId(alloc, "second");
    var reader = try Store.initReadOnlyFromHome(alloc, ctx.home, ctx.workspace);
    defer reader.deinit(alloc);
    const selected = (try reader.readRememberedSessionId(alloc)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("second", selected);
    try std.testing.expectError(error.SessionStoreReadOnly, reader.rememberSessionId(alloc, "third"));
    var other = try Store.initReadOnlyFromHome(alloc, ctx.home, "/other-workspace");
    defer other.deinit(alloc);
    try std.testing.expect((try other.readRememberedSessionId(alloc)) == null);
    var directory = (try ctx.store.openRememberedDirectory(false)).?;
    defer directory.close();
    const name = ctx.store.rememberedSessionFilename();
    const stat = try directory.dir.statFile(io_mod.getIo(), &name, .{});
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    var file = try directory.dir.openFile(io_mod.getIo(), &name, .{ .mode = .read_write });
    defer file.close(io_mod.getIo());
    const read_only_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
        @enumFromInt(@as(std.os.windows.DWORD, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })))
    else
        io_mod.private_file_permissions.setReadOnly(true);
    try file.setPermissions(io_mod.getIo(), read_only_permissions);
    try std.testing.expectError(error.AccessDenied, ctx.store.rememberSessionId(alloc, "third"));
    try file.setPermissions(io_mod.getIo(), io_mod.private_file_permissions);
    const preserved = (try reader.readRememberedSessionId(alloc)).?;
    defer alloc.free(preserved);
    try std.testing.expectEqualStrings("second", preserved);
    try directory.dir.deleteFile(io_mod.getIo(), &name);
    try directory.dir.symLink(io_mod.getIo(), "elsewhere", &name, .{});
    if (ctx.store.readRememberedSessionId(alloc)) |value| {
        if (value) |id| alloc.free(id);
        return error.TestExpectedError;
    } else |_| {}
}

test "remembered session reader retains an opened version across atomic replacement" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    try ctx.store.rememberSessionId(alloc, "before");
    var directory = (try ctx.store.openRememberedDirectory(false)).?;
    defer directory.close();
    const name = ctx.store.rememberedSessionFilename();
    var opened = try io_mod.openFileNoFollow(directory.dir, &name, .{ .follow_symlinks = false });
    defer opened.close(io_mod.getIo());
    try ctx.store.rememberSessionId(alloc, "after");
    const prior = try Store.readRememberedSessionFile(alloc, &opened);
    defer alloc.free(prior);
    try std.testing.expectEqualStrings("before", prior);
    const current = (try ctx.store.readRememberedSessionId(alloc)).?;
    defer alloc.free(current);
    try std.testing.expectEqualStrings("after", current);
}

test "session resume rejects corrupt and truncated metadata without rewriting saved bytes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const id = "damaged-metadata";
    try createHistoryPageFixture(alloc, ctx.store, id, ctx.workspace, 1, "retained");
    const events_before = try readFixtureFile(alloc, ctx.store, id, "events.jsonl", 4096);
    defer alloc.free(events_before);
    for ([_]struct { bytes: []const u8, expected: anyerror }{
        .{ .bytes = "{broken", .expected = error.InvalidSessionFormat },
        .{ .bytes = "{\"schema_version\":4,\"id\":\"damaged-metadata\"", .expected = error.InvalidSessionFormat },
        .{ .bytes = "{\"schema_version\":4}", .expected = error.InvalidSessionMetadata },
    }) |case| {
        try writeFixtureEntry(alloc, ctx.store, id, "session.json", case.bytes);
        try std.testing.expectError(case.expected, ctx.store.loadReadOnly(alloc, id));
        try std.testing.expectError(case.expected, ctx.store.resumeTargetForWrite(alloc, .{ .id = id }, ctx.workspace, .{}));
        const metadata_after = try readFixtureFile(alloc, ctx.store, id, "session.json", 4096);
        defer alloc.free(metadata_after);
        try std.testing.expectEqualStrings(case.bytes, metadata_after);
        const events_after = try readFixtureFile(alloc, ctx.store, id, "events.jsonl", 4096);
        defer alloc.free(events_after);
        try std.testing.expectEqualStrings(events_before, events_after);
    }
}

test "live session writer excludes a concurrent exact resume until its lock is released" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const id = "concurrent-writer";
    try createHistoryPageFixture(alloc, ctx.store, id, ctx.workspace, 1, "original");
    var writer = try ctx.store.resumeForWrite(alloc, id);
    var writer_owned = true;
    defer if (writer_owned) writer.deinit(alloc);
    const before = try writer.conversation_writer.readAllForTest(alloc);
    defer alloc.free(before);
    const Contender = struct {
        store: Store,
        result: ?anyerror = null,

        fn run(self: *@This()) void {
            var unexpected = self.store.resumeTargetForWrite(std.testing.allocator, .{ .id = "concurrent-writer" }, self.store.workspace_root, .{ .log = .{ .session_lock_deadline_ms = 0 } }) catch |err| {
                self.result = err;
                return;
            };
            unexpected.deinit(std.testing.allocator);
        }
    };
    var contender = Contender{ .store = ctx.store };
    const thread = try std.Thread.spawn(.{}, Contender.run, .{&contender});
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, error.SessionBusy), contender.result);
    const after = try writer.conversation_writer.readAllForTest(alloc);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
    _ = try writer.appendEvent(alloc, .{ .preferences_changed = .{ .fast_mode = true } }, 30);
    writer.deinit(alloc);
    writer_owned = false;
    var resumed = try ctx.store.resumeForWrite(alloc, id);
    defer resumed.deinit(alloc);
    try std.testing.expect(resumed.state.preferences.fast_mode);
    try std.testing.expectEqualStrings("original-0", resumed.state.history[0].assistant.user.text);
}

test "subagent child owner marker is immutable across repeated and foreign claims" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const id = "owned-child";
    try createHistoryPageFixture(alloc, ctx.store, id, ctx.workspace, 0, "unused");
    const owner = subagent_child_state.Store{ .sessions = &ctx.store, .parent_id = "original-parent" };
    try owner.markChildSession(alloc, id);
    var child_dir = try ctx.store.openSessionDir(id);
    defer child_dir.close();
    const before = try readFixtureFile(alloc, ctx.store, id, "subagent/owner.json", 4096);
    defer alloc.free(before);
    const before_stat = try child_dir.dir.statFile(std.testing.io, "subagent/owner.json", .{});
    try owner.markChildSession(alloc, id);
    const foreign = subagent_child_state.Store{ .sessions = &ctx.store, .parent_id = "foreign-parent" };
    try std.testing.expectError(error.InvalidParentId, foreign.markChildSession(alloc, id));
    const after = try readFixtureFile(alloc, ctx.store, id, "subagent/owner.json", 4096);
    defer alloc.free(after);
    const after_stat = try child_dir.dir.statFile(std.testing.io, "subagent/owner.json", .{});
    try std.testing.expectEqualStrings("{\"schema_version\":1,\"parent_id\":\"original-parent\"}", before);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqual(before_stat.inode, after_stat.inode);
    try std.testing.expectEqual(before_stat.mtime, after_stat.mtime);
    try std.testing.expect(try owner.ownsChildSession(alloc, id));
    try std.testing.expect(!try foreign.ownsChildSession(alloc, id));
    try std.testing.expect(try subagent_child_state.isManagedChildSession(ctx.store, alloc, id));
    try std.testing.expectError(error.FileNotFound, child_dir.dir.statFile(std.testing.io, "subagent/children.json", .{}));
}

test "owned subagent child registry validates missing empty and malformed identities" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const parent = "registry-parent";
    try createHistoryPageFixture(alloc, ctx.store, parent, ctx.workspace, 0, "unused");
    const absent = try ctx.store.loadOwnedSubagentChildIds(alloc, parent);
    defer alloc.free(absent);
    try std.testing.expectEqual(@as(usize, 0), absent.len);
    var capability = try ctx.store.openSubagentControlCapabilityWritable(alloc, parent, .{});
    defer capability.deinit();
    var file = try capability.createExclusiveFile(alloc, .subagent_control, "children.json");
    file.deinit();
    for ([_]struct { bytes: []const u8, expected: []const []const u8 }{
        .{ .bytes = "{\"parent_id\":\"registry-parent\",\"children\":[]}", .expected = &.{} },
        .{ .bytes = "{\"parent_id\":\"registry-parent\",\"children\":[{\"id\":\"valid-child\"}]}", .expected = &.{"valid-child"} },
    }) |case| {
        try writeFixtureEntry(alloc, ctx.store, parent, "subagent/children.json", case.bytes);
        const ids = try ctx.store.loadOwnedSubagentChildIds(alloc, parent);
        defer {
            for (ids) |child_id| alloc.free(child_id);
            alloc.free(ids);
        }
        try std.testing.expectEqual(case.expected.len, ids.len);
        for (ids, case.expected) |child_id, expected| try std.testing.expectEqualStrings(expected, child_id);
    }
    for ([_][]const u8{
        "{\"parent_id\":\"foreign-parent\",\"children\":[]}",
        "{\"parent_id\":\"registry-parent\",\"children\":[{\"id\":\"valid\"},{\"id\":\"../escape\"}]}",
        "{\"parent_id\":\"registry-parent\",\"children\":[{\"id\":\"valid\"},{\"id\":17}]}",
    }) |bytes| {
        try writeFixtureEntry(alloc, ctx.store, parent, "subagent/children.json", bytes);
        try std.testing.expectError(error.InvalidSubagentState, ctx.store.loadOwnedSubagentChildIds(alloc, parent));
    }
}

test "owned subagent child registry enforces maximum count and inclusive byte bounds" {
    try test_tier.requireSlow();
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ctx = try initTempStore(alloc, &tmp);
    defer ctx.deinit(alloc);
    const parent = "registry-parent";
    try createHistoryPageFixture(alloc, ctx.store, parent, ctx.workspace, 0, "unused");
    var capability = try ctx.store.openSubagentControlCapabilityWritable(alloc, parent, .{});
    defer capability.deinit();
    var file = try capability.createExclusiveFile(alloc, .subagent_control, "children.json");
    file.deinit();
    for ([_]usize{ subagent_child_state.max_children, subagent_child_state.max_children + 1 }) |count| {
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer bytes.deinit();
        try bytes.writer.writeAll("{\"parent_id\":\"registry-parent\",\"children\":[");
        for (0..count) |index| {
            if (index != 0) try bytes.writer.writeByte(',');
            try bytes.writer.print("{{\"id\":\"child-{d}\"}}", .{index});
        }
        try bytes.writer.writeAll("]}");
        try writeFixtureEntry(alloc, ctx.store, parent, "subagent/children.json", bytes.written());
        if (count > subagent_child_state.max_children) {
            try std.testing.expectError(error.InvalidSubagentState, ctx.store.loadOwnedSubagentChildIds(alloc, parent));
        } else {
            const ids = try ctx.store.loadOwnedSubagentChildIds(alloc, parent);
            defer {
                for (ids) |child_id| alloc.free(child_id);
                alloc.free(ids);
            }
            try std.testing.expectEqual(count, ids.len);
            for (ids, 0..) |child_id, index| {
                var expected: [32]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "child-{d}", .{index}), child_id);
            }
        }
    }
    const prefix = "{\"parent_id\":\"registry-parent\",\"children\":[]}";
    const maximum_bytes = 512 * 1024;
    const padded = try alloc.alloc(u8, maximum_bytes + 1);
    defer alloc.free(padded);
    @memset(padded, ' ');
    @memcpy(padded[0..prefix.len], prefix);
    try writeFixtureEntry(alloc, ctx.store, parent, "subagent/children.json", padded[0..maximum_bytes]);
    const empty = try ctx.store.loadOwnedSubagentChildIds(alloc, parent);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try writeFixtureEntry(alloc, ctx.store, parent, "subagent/children.json", padded);
    try std.testing.expectError(error.StreamTooLong, ctx.store.loadOwnedSubagentChildIds(alloc, parent));
}
