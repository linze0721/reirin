const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_log = @import("session_log.zig");

const Allocator = std.mem.Allocator;

/// Why a candidate was retained, excluded, or selected during discovery. Used
/// only for structured tracing.
pub const DiscoveryCause = enum {
    listable,
    workspace_mismatch,
    missing_manifest,
    invalid_manifest,
    unsupported_schema,
    unsafe_path,
};

/// Where a listed session lives. `omp` rows describe an oh-my-pi JSONL file;
/// opening one links it to a native `omp-<id>` mirror session first.
pub const SessionSource = enum {
    native,
    omp,
};

/// Lightweight session metadata returned by `Store.list`. Owns its string
/// fields; the caller frees with `deinit`.
pub const SessionSummary = struct {
    id: []u8,
    workspace_root: ?[]u8 = null,
    origin_workspace_root: ?[]u8 = null,
    title: ?[]u8 = null,
    preview: ?[]u8 = null,
    display_metadata_present: bool = false,
    created_at_ms: i64,
    updated_at_ms: i64,
    conversation_language: session.ConversationLanguage,
    history_len: usize,
    has_checkpoint: bool = false,
    has_managed_children: bool = false,
    source: SessionSource = .native,
    /// Absolute omp JSONL path; set only for `source == .omp`.
    omp_path: ?[]u8 = null,

    pub fn hasResumableContent(self: SessionSummary) bool {
        return self.history_len != 0 or self.has_checkpoint or self.has_managed_children;
    }

    /// Frees owned summary strings and poisons the value.
    pub fn deinit(self: *SessionSummary, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        if (self.workspace_root) |wr| mem_utils.free(alloc, wr);
        if (self.origin_workspace_root) |wr| mem_utils.free(alloc, wr);
        if (self.title) |title| mem_utils.free(alloc, title);
        if (self.preview) |preview| mem_utils.free(alloc, preview);
        if (self.omp_path) |path| mem_utils.free(alloc, path);
        self.* = undefined;
    }
};

pub const ResumableSessionContinuation = struct {
    updated_at_ms: i64,
    id: []const u8,
};

pub const ResumableSessionPage = struct {
    summaries: std.ArrayList(SessionSummary) = .empty,
    has_more: bool = false,

    pub fn deinit(self: *ResumableSessionPage, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        self.* = undefined;
    }
};

pub const SessionListScope = enum {
    current_workspace,
    all_workspaces,
};

pub const SessionListPage = struct {
    summaries: std.ArrayList(SessionSummary) = .empty,
    has_more: bool = false,
    skipped_invalid: usize = 0,

    pub fn deinit(self: *SessionListPage, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        self.* = undefined;
    }
};

/// A resumable writable session handle, re-exported from `session_log` so the
/// store's public surface is self-contained.
pub const LoadedWritableSession = session_log.LoadedWritableSession;

/// Selector for a resume request: the most recent session, or a specific id.
pub const ResumeTarget = union(enum) {
    last,
    id: []const u8,
};

/// Options controlling a resume. `log` is threaded into the canonical log layer.
pub const ResumeOptions = struct {
    log: session_log.Options = .{},
};

/// A read-only load of a session: its summary and full durable state. Owns
/// both nested values.
pub const ReadOnlyDetail = struct {
    summary: SessionSummary,
    state: session_codec.DurableSessionState,

    /// Frees the owned summary and state and poisons the value.
    pub fn deinit(self: *ReadOnlyDetail, alloc: Allocator) void {
        self.summary.deinit(alloc);
        self.state.deinit(alloc);
        self.* = undefined;
    }
};

/// A bounded, independently-owned chronological slice of canonical history.
/// The session store remains the authority; callers must deinit this page.
pub const HistoryPage = struct {
    session_id: []u8,
    revision_ms: i64,
    history_len: usize,
    turns: []session.HistoryTurn,
    next_cursor: ?[]u8 = null,

    pub fn deinit(self: *HistoryPage, alloc: Allocator) void {
        mem_utils.free(alloc, self.session_id);
        session.freeHistoryTurnSlice(alloc, self.turns);
        if (self.next_cursor) |cursor| mem_utils.free(alloc, cursor);
        self.* = undefined;
    }
};

pub const SessionRecoveryStatus = enum {
    recovered,
    recovered_with_unverified_artifacts,
    indeterminate,
};

pub const SessionRecoveryResult = struct {
    source_session_id: []u8,
    recovered_session_id: []u8,
    history_len: usize,
    status: SessionRecoveryStatus = .recovered,
    usage_incomplete: bool = false,

    pub fn deinit(self: *SessionRecoveryResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.source_session_id);
        mem_utils.free(alloc, self.recovered_session_id);
        self.* = undefined;
    }
};

/// One class of integrity problem `doctor` can report for a session.
pub const DoctorIssueKind = enum {
    canonical_state_invalid,
    cleanup_candidate,
    unsafe_path,
};

/// A single `doctor` finding. `bytes`/`growth_*` carry sizes for the size- and
/// growth-based kinds and are null otherwise. Owns `session_id`.
pub const DoctorDiagnostic = struct {
    session_id: []u8,
    kind: DoctorIssueKind,
    bytes: ?u64 = null,
    growth_bytes: ?u64 = null,
    growth_frames: ?u64 = null,

    /// Frees the owned session id and poisons the value.
    pub fn deinit(self: *DoctorDiagnostic, alloc: Allocator) void {
        mem_utils.free(alloc, self.session_id);
        self.* = undefined;
    }
};

/// Bounded `doctor` inspection output. Owns `diagnostics`; caller frees with
/// `deinit`, or moves the list out with `takeDiagnostics`.
pub const DoctorInspectionResult = struct {
    diagnostics: std.ArrayList(DoctorDiagnostic) = .empty,
    inspected_count: usize = 0,
    truncated: bool = false,

    pub fn deinit(self: *DoctorInspectionResult, alloc: Allocator) void {
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }

    pub fn takeDiagnostics(self: *DoctorInspectionResult) std.ArrayList(DoctorDiagnostic) {
        const diagnostics = self.diagnostics;
        self.diagnostics = .empty;
        return diagnostics;
    }
};

/// Copyable store state shared with discovery without introducing a
/// dependency on the `Store` facade. `canonical_root` retains value semantics.
pub const StoreContext = struct {
    sessions_dir: []const u8,
    home_dir: []const u8,
    workspace_root: []const u8,
    canonical_root: session_log.Root,
};
