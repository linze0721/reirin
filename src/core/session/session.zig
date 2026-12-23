const std = @import("std");
const model_provider = @import("../config/model_provider.zig");
const kernel_agent = @import("../agent/runtime/agent.zig");
const core_types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const language_script = @import("../shared/language_script.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const image_attachments = @import("../images/image_attachments.zig");
const web_fetch_artifacts = @import("web_fetch_artifacts.zig");
const command_replay_store = @import("command_replay_store.zig");
pub const session_usage = @import("session_usage.zig");
pub const profile_usage_runtime = @import("profile_usage_runtime.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const test_env = @import("../shared/test_env.zig");
const localized_text = @import("../i18n/localized_text.zig");
const Allocator = std.mem.Allocator;

pub const interrupted_turn_notice: core_types.SemanticNotice = .{
    .topic = "system",
    .tone = .cancelled,
    .body = localized_text.text(.ui_transcript, "turn_cancelled"),
};

pub const failed_turn_notice: core_types.SemanticNotice = .{
    .topic = "system",
    .tone = .@"error",
    .body = localized_text.text(.ui_transcript, "turn_failed"),
};

pub fn interruptedTurnNotice(entry: InterruptedHistoryTurn) core_types.SemanticNotice {
    return switch (entry.terminal_reason) {
        .cancelled => interrupted_turn_notice,
        .failed => failed_turn_notice,
    };
}

pub const interrupted_turn_context =
    "<turn_aborted>\n" ++
    "The previous turn ended before completion. Any tools or commands may have partially executed. " ++
    "Do not continue this request unless the user explicitly asks to continue.\n" ++
    "</turn_aborted>";

pub fn projectSnapshotLocator(buffer: []u8, path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    return std.fmt.bufPrint(buffer, "images/{s}", .{std.fs.path.basename(path)});
}

pub const interrupted_before_completion_output = "The previous response ended before completion.";
pub const aborted_tool_output = "aborted by user";

/// Conversation language tag stored in session records.
pub const ConversationLanguage = core_types.ConversationLanguage;
/// Image attachment metadata stored on user turns.
pub const ImageAttachment = core_types.ImageAttachment;
/// User-side text and image attachments for a stored history turn.
pub const UserTurn = core_types.UserTurn;
/// Gateway tool call metadata stored when an interrupted turn is cancelled during a tool call.
pub const ToolCall = core_types.ToolCall;
/// Stored assistant response paired with the user turn that produced it.
pub const AssistantHistoryTurn = core_types.AssistantHistoryTurn;
/// Stored background command metadata paired with the user turn that produced it.
pub const CancelledCommandPresentation = core_types.CancelledCommandPresentation;
/// Stored interrupted turn marker, optionally paired with the active tool call.
pub const InterruptedHistoryTurn = core_types.InterruptedHistoryTurn;
pub const InterruptedTerminalReason = core_types.InterruptedTerminalReason;

fn formatInterruptedToolOutput(
    alloc: Allocator,
    entry: InterruptedHistoryTurn,
) ![]u8 {
    const presentation = entry.cancelled_command orelse
        return mem_utils.dupe(alloc, aborted_tool_output);
    const replay = presentation.output_replay orelse
        return mem_utils.dupe(alloc, aborted_tool_output);
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return mem_utils.dupe(alloc, aborted_tool_output),
    };
    return command_replay_store.appendModelHandleNotice(
        alloc,
        aborted_tool_output,
        descriptor.handle,
    ) catch |err| switch (err) {
        error.InvalidReplayHandle => {
            telemetry.log(.warn, "session", .{}, "cancelled command replay handle omitted from model context handle_bytes={d}", .{descriptor.handle.len});
            return mem_utils.dupe(alloc, aborted_tool_output);
        },
        else => return err,
    };
}

/// Stored compacted context summary produced by core history compaction.
pub const CompactedSummaryHistoryTurn = core_types.CompactedSummaryHistoryTurn;
/// One persisted session history record.
pub const HistoryTurn = core_types.HistoryTurn;
pub const freeUserTurn = core_types.freeUserTurn;
pub const dupeUserTurn = core_types.dupeUserTurn;
pub const max_work_id_bytes: usize = 128;

pub const WorkIdAssociation = enum {
    none,
    copy_event,
    already_associated,
};

pub const WorkIdError = error{
    InvalidWorkId,
    ConflictingWorkId,
};

pub fn validateWorkId(work_id: []const u8) WorkIdError!void {
    if (work_id.len == 0 or work_id.len > max_work_id_bytes or
        !std.unicode.utf8ValidateSlice(work_id) or
        std.mem.indexOfScalar(u8, work_id, 0) != null)
    {
        return error.InvalidWorkId;
    }
}

pub fn historyTurnWorkId(turn: HistoryTurn) ?[]const u8 {
    return switch (turn) {
        .assistant => |entry| entry.user.work_id,
        .interrupted => |entry| entry.user.work_id,
        .compacted_summary => null,
    };
}

/// Purely decides how authoritative event provenance relates to one turn.
pub fn decideWorkIdAssociation(
    turn: HistoryTurn,
    event_work_id: ?[]const u8,
) WorkIdError!WorkIdAssociation {
    const turn_work_id = historyTurnWorkId(turn);
    if (turn_work_id) |work_id| try validateWorkId(work_id);
    if (event_work_id) |work_id| try validateWorkId(work_id);

    if (event_work_id == null) {
        return if (turn_work_id == null) .none else error.ConflictingWorkId;
    }
    if (turn == .compacted_summary) return error.ConflictingWorkId;
    if (turn_work_id) |work_id| {
        return if (std.mem.eql(u8, work_id, event_work_id.?))
            .already_associated
        else
            error.ConflictingWorkId;
    }
    return .copy_event;
}

/// Installs a separately owned work ID after pure association succeeds.
pub fn copyWorkIdToTurn(
    alloc: Allocator,
    turn: *HistoryTurn,
    work_id: []const u8,
) (Allocator.Error || WorkIdError)!void {
    if (try decideWorkIdAssociation(turn.*, work_id) != .copy_event) return;
    const owned = try mem_utils.dupe(alloc, work_id);
    switch (turn.*) {
        .assistant => |*entry| entry.user.work_id = owned,
        .interrupted => |*entry| entry.user.work_id = owned,
        .compacted_summary => unreachable,
    }
}

pub const freeHistoryTurn = core_types.freeHistoryTurn;
pub const dupeToolCall = core_types.dupeToolCall;
pub const freeToolCall = core_types.freeToolCall;
pub const freeCompletedToolNames = core_types.freeCompletedToolNames;
pub const ExecutionMemory = core_types.ExecutionMemory;
pub const ToolExecutionStep = core_types.ToolExecutionStep;
pub const PersistedToolResult = core_types.PersistedToolResult;
pub const PersistedToolStatus = core_types.PersistedToolStatus;
pub const FileEvidence = core_types.FileEvidence;
pub const FileEvidenceAction = core_types.FileEvidenceAction;
pub const freeExecutionMemory = core_types.freeExecutionMemory;
pub const freeToolCallSlice = core_types.freeToolCallSlice;
pub const freePersistedToolResults = core_types.freePersistedToolResults;

/// Builds a sorted, independently owned attachment catalog from complete
/// canonical history plus current-turn images. The caller frees the returned
/// slice with `core_types.freeImageAttachmentSlice` using the same allocator.
pub fn collect_image_catalog(
    alloc: Allocator,
    canonical_history: []const HistoryTurn,
    current_images: []const ImageAttachment,
) (Allocator.Error || error{
    ImageCatalogTooLarge,
    InvalidImageId,
    DuplicateImageId,
})![]ImageAttachment {
    var attachment_count = current_images.len;
    for (canonical_history) |turn| {
        attachment_count = std.math.add(
            usize,
            attachment_count,
            images_for_history_turn(turn).len,
        ) catch return error.ImageCatalogTooLarge;
    }
    if (attachment_count == 0) return &.{};

    const catalog = try alloc.alloc(ImageAttachment, attachment_count);
    errdefer mem_utils.free(alloc, catalog);
    var copied: usize = 0;
    errdefer for (catalog[0..copied]) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    };

    for (canonical_history) |turn| {
        for (images_for_history_turn(turn)) |attachment| {
            catalog[copied] = try dupeImageAttachment(alloc, attachment);
            copied += 1;
        }
    }
    for (current_images) |attachment| {
        catalog[copied] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }

    sort_utils.sort(ImageAttachment, catalog, {}, image_id_less_than);
    var previous_id: ?usize = null;
    for (catalog) |attachment| {
        if (attachment.id == 0) return error.InvalidImageId;
        if (previous_id == attachment.id) return error.DuplicateImageId;
        previous_id = attachment.id;
    }
    return catalog;
}

/// Returns a new owned catalog containing any image authority introduced by a
/// completed history turn. Existing IDs must either match exactly or the
/// queued catalog is rejected as stale.
pub fn merge_image_catalog_history_turn(
    alloc: Allocator,
    catalog: []const ImageAttachment,
    turn: HistoryTurn,
) (Allocator.Error || error{
    ImageCatalogTooLarge,
    InvalidImageId,
    DuplicateImageId,
    StaleImageCatalog,
})![]ImageAttachment {
    try validate_image_catalog(catalog);
    const additions = images_for_history_turn(turn);
    var missing_count: usize = 0;
    for (additions, 0..) |addition, index| {
        if (addition.id == 0) return error.InvalidImageId;
        for (additions[0..index]) |prior| {
            if (prior.id == addition.id) return error.DuplicateImageId;
        }
        if (image_attachment_for_id(catalog, addition.id)) |existing| {
            if (!image_attachments_equal(existing, addition)) return error.StaleImageCatalog;
        } else {
            missing_count += 1;
        }
    }

    const attachment_count = std.math.add(usize, catalog.len, missing_count) catch
        return error.ImageCatalogTooLarge;
    if (attachment_count == 0) return &.{};
    const merged = try alloc.alloc(ImageAttachment, attachment_count);
    errdefer mem_utils.free(alloc, merged);
    var copied: usize = 0;
    errdefer for (merged[0..copied]) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    };
    for (catalog) |attachment| {
        merged[copied] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    for (additions) |attachment| {
        if (image_attachment_for_id(catalog, attachment.id) != null) continue;
        merged[copied] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    sort_utils.sort(ImageAttachment, merged, {}, image_id_less_than);
    return merged;
}

fn validate_image_catalog(catalog: []const ImageAttachment) error{
    InvalidImageId,
    DuplicateImageId,
}!void {
    var previous_id: ?usize = null;
    for (catalog) |attachment| {
        if (attachment.id == 0) return error.InvalidImageId;
        if (previous_id != null and previous_id.? >= attachment.id) {
            if (previous_id.? == attachment.id) return error.DuplicateImageId;
            return error.InvalidImageId;
        }
        previous_id = attachment.id;
    }
}

fn image_attachment_for_id(
    attachments: []const ImageAttachment,
    id: usize,
) ?ImageAttachment {
    for (attachments) |attachment| {
        if (attachment.id == id) return attachment;
    }
    return null;
}

fn image_attachments_equal(lhs: ImageAttachment, rhs: ImageAttachment) bool {
    return lhs.id == rhs.id and
        std.mem.eql(u8, lhs.path, rhs.path) and
        std.mem.eql(u8, lhs.media_type, rhs.media_type) and
        mem_utils.optionalEql(lhs.snapshot_path, rhs.snapshot_path) and
        mem_utils.optionalEql(lhs.snapshot_sha256, rhs.snapshot_sha256);
}

fn images_for_history_turn(turn: HistoryTurn) []const ImageAttachment {
    return switch (turn) {
        .compacted_summary => &.{},
        .assistant => |entry| entry.user.images,
        .interrupted => |entry| entry.user.images,
    };
}
fn image_id_less_than(_: void, lhs: ImageAttachment, rhs: ImageAttachment) bool {
    return lhs.id < rhs.id;
}

pub fn repairPersistedToolArguments(
    alloc: Allocator,
    calls: []ToolCall,
    results: []PersistedToolResult,
) !void {
    for (calls) |call| {
        if (call.argument_integrity != .valid) {
            _ = try persistedResultForMalformedCall(calls, results, call);
        }
    }

    for (calls) |*call| {
        if (call.argument_integrity == .valid) continue;
        const result = try persistedResultForMalformedCall(calls, results, call.*);
        const integrity = call.argument_integrity;
        if (integrity == .non_object_json) {
            // Repair replay input without changing what the stored result says happened.
            if (call.provider_result != null or result.provider_native) {
                call.provenance = .provider_executed;
                call.argument_integrity = .valid;
                continue;
            }
            const safe_arguments = try mem_utils.dupe(alloc, "{}");
            mem_utils.free(alloc, call.arguments_json);
            call.arguments_json = safe_arguments;
            call.argument_integrity = .valid;
            tracePersistedToolArgumentsRepair(call.*, true, integrity);
            continue;
        }
        const failure_output = try tool_result_errors.malformedToolArgumentsJson(alloc, call.name, null);

        mem_utils.free(alloc, result.output);
        if (result.output_handle) |handle| mem_utils.free(alloc, handle);
        if (result.preview) |preview| mem_utils.free(alloc, preview);
        result.status = .failure;
        result.output = failure_output;
        result.output_handle = null;
        result.preview = null;
        result.output_bytes = failure_output.len;
        result.stored_output_bytes = failure_output.len;
        result.truncated = false;
        result.provider_native = false;
        call.argument_integrity = .valid;
        tracePersistedToolArgumentsRepair(call.*, true, integrity);
    }
}

pub fn repairPersistedInterruptedToolArguments(
    alloc: Allocator,
    call: *ToolCall,
) Allocator.Error!void {
    if (call.argument_integrity == .valid) return;
    const integrity = call.argument_integrity;
    if (integrity == .non_object_json) {
        if (call.provider_result != null) {
            call.provenance = .provider_executed;
            call.argument_integrity = .valid;
            return;
        }
        const safe_arguments = try mem_utils.dupe(alloc, "{}");
        mem_utils.free(alloc, call.arguments_json);
        call.arguments_json = safe_arguments;
    }
    call.argument_integrity = .valid;
    tracePersistedToolArgumentsRepair(call.*, false, integrity);
}

fn persistedResultForMalformedCall(
    calls: []ToolCall,
    results: []PersistedToolResult,
    call: ToolCall,
) !*PersistedToolResult {
    var matching_calls: usize = 0;
    for (calls) |candidate| {
        if (std.mem.eql(u8, candidate.id, call.id)) matching_calls += 1;
    }
    if (matching_calls != 1) return error.InvalidSessionFormat;

    var matched_result: ?*PersistedToolResult = null;
    for (results) |*result| {
        if (!std.mem.eql(u8, result.tool_call_id, call.id)) continue;
        if (matched_result != null) return error.InvalidSessionFormat;
        matched_result = result;
    }

    const result = matched_result orelse return error.InvalidSessionFormat;
    if (!std.mem.eql(u8, result.tool_name, call.name)) return error.InvalidSessionFormat;
    return result;
}

fn tracePersistedToolArgumentsRepair(
    call: ToolCall,
    paired_result: bool,
    integrity: core_types.ToolArgumentIntegrity,
) void {
    telemetry.event(.warn, "session", "persisted_tool_arguments_repaired", .{}, "call_id={s} tool={s} failure={s} paired_result={s}", .{ call.id, call.name, @tagName(integrity), if (paired_result) "true" else "false" });
}

pub const WebFetchArtifactState = union(enum) {
    none,
    store: web_fetch_artifacts.Store,
    unavailable: anyerror,
};

const shell_id_key_raw = "\"session_id\":\"shell-";
const shell_id_key_escaped = "\\\"session_id\\\":\\\"shell-";

/// Collect every shell execution id referenced by restored history turns into
/// `out` (deduplicated; slices borrow from the turns, so history must outlive
/// the list). Matches both raw and JSON-escaped tool result envelopes.
fn collectReferencedShellIds(
    alloc: Allocator,
    history: []const HistoryTurn,
    out: *std.ArrayList([]const u8),
) !void {
    for (history) |turn| {
        switch (turn) {
            .assistant => |entry| {
                if (entry.provider_replay) |replay|
                    try collectShellIdsFromText(alloc, replay.parts_json, out);
                try collectShellIdsFromExecution(alloc, entry.execution, out);
            },
            .interrupted => |entry| {
                if (entry.tool_call) |call| {
                    try collectShellIdsFromText(alloc, call.arguments_json, out);
                    if (call.provider_result) |result|
                        try collectShellIdsFromText(alloc, result, out);
                }
                try collectShellIdsFromExecution(alloc, entry.execution, out);
            },
            .compacted_summary => {},
        }
    }
}

fn collectShellIdsFromExecution(
    alloc: Allocator,
    execution: core_types.ExecutionMemory,
    out: *std.ArrayList([]const u8),
) !void {
    for (execution.tool_steps) |step| {
        for (step.tool_calls) |call| {
            try collectShellIdsFromText(alloc, call.arguments_json, out);
            if (call.provider_result) |result|
                try collectShellIdsFromText(alloc, result, out);
        }
        for (step.tool_results) |result| {
            try collectShellIdsFromText(alloc, result.output, out);
            if (result.preview) |preview|
                try collectShellIdsFromText(alloc, preview, out);
        }
        if (step.provider_replay) |replay|
            try collectShellIdsFromText(alloc, replay.parts_json, out);
    }
}

/// True when restored history references shell execution handles that `exec`
/// does not own. Registry membership, not the resume event, decides staleness:
/// in-process resumes share the registry with executions started by this
/// process, so those handles stay valid and stay quiet.
fn detectStaleShellHandles(
    alloc: Allocator,
    history: []const HistoryTurn,
    exec: *managed_execution.Runtime,
) !bool {
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, history, &ids);
    for (ids.items) |id| {
        // An id evicted under the unread-result bound was owned by this
        // process; reading it reports ExecutionOutputExpired instead.
        if (exec.stateFor(id) == null and !exec.isExpired(id)) return true;
    }
    return false;
}

/// Records on `session` whether restored history references stale shell
/// handles. Resume seams call it once after restore; a failed scan is logged
/// and treated as not stale.
pub fn updateStaleShellHandles(
    session: *SessionRuntime,
    alloc: Allocator,
    history: []const HistoryTurn,
    exec: *managed_execution.Runtime,
    telemetry_context: telemetry.Context,
) void {
    session.has_stale_shell_handles = detectStaleShellHandles(alloc, history, exec) catch |err| blk: {
        telemetry.event(
            .warn,
            "session",
            "stale_shell_handle_scan",
            telemetry_context,
            "outcome=skipped err={s}",
            .{@errorName(err)},
        );
        break :blk false;
    };
}

fn collectShellIdsFromText(alloc: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    try collectShellIdsWithKey(alloc, text, shell_id_key_raw, out);
    try collectShellIdsWithKey(alloc, text, shell_id_key_escaped, out);
}

fn collectShellIdsWithKey(alloc: Allocator, text: []const u8, key: []const u8, out: *std.ArrayList([]const u8)) !void {
    var from: usize = 0;
    while (std.mem.find(u8, text[from..], key)) |rel| {
        const at = from + rel;
        from = at + key.len;
        const id_start = at + key.len - "shell-".len;
        var id_end = id_start + "shell-".len;
        // Counter ids are digits; interactive terminal ids are base64url. Both
        // share the charset checked by validHistoricalSessionId.
        while (id_end < text.len) : (id_end += 1) {
            const byte = text[id_end];
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') break;
        }
        if (id_end == id_start + "shell-".len) continue;
        const id = text[id_start..id_end];
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, id)) break;
        } else try out.append(alloc, id);
    }
}

const ContextNoticeAudience = enum { transcript, acp };

pub const SessionRuntime = struct {
    agent: kernel_agent.Agent = .{},
    context_notice_hashes: std.AutoHashMapUnmanaged(u64, std.EnumSet(ContextNoticeAudience)) = .empty,
    context_notice_lock: std.Io.Mutex = .init,
    web_fetch_artifacts: WebFetchArtifactState = .none,
    language_lock: std.Io.Mutex = .init,
    conversation_language: ConversationLanguage = ConversationLanguage.default(),
    usage: session_usage.Usage = session_usage.Usage.initFresh(),
    profile_usage: profile_usage_runtime.Runtime = .{},
    permission_state_lock: std.Io.Mutex = .init,
    permission_state: session_permission_state.State = .{},
    /// In-memory boundary for handle-free history loaded without writer
    /// provenance. It is never persisted; accepted checkpoints move the model
    /// window beyond it.
    unversioned_history_len: usize = 0,
    /// True when restored history references shell execution handles that this
    /// process does not own. Resume seams set it once after restore, before the
    /// first agent turn of the resumed session, so no lock is required.
    has_stale_shell_handles: bool = false,

    pub fn deinit(self: *SessionRuntime, alloc: Allocator) void {
        self.clearWebFetchArtifacts();
        self.usage.configurePublicationSink(null);
        self.usage.configureCheckpointSink(null);
        self.usage.deinit(alloc);
        self.profile_usage.deinit(alloc);
        self.permission_state.deinit(alloc);
        self.agent.deinit(alloc);
        self.context_notice_hashes.deinit(alloc);
    }

    pub fn initializeProfileUsage(
        self: *SessionRuntime,
        alloc: Allocator,
        home_path: ?[]const u8,
    ) !profile_usage_runtime.InitializeOutcome {
        self.usage.configurePublicationSink(null);
        return self.profile_usage.initialize(alloc, home_path);
    }

    /// Attaches callbacks only after the host has placed SessionRuntime at its
    /// final address.
    pub fn attachProfileUsagePublisher(
        self: *SessionRuntime,
        alloc: Allocator,
    ) void {
        self.usage.configurePublicationSink(
            if (self.profile_usage.isAvailable())
                self.profile_usage.publisherSink(alloc)
            else
                null,
        );
    }

    pub fn ensureProfileUsageReadable(
        self: *SessionRuntime,
        alloc: Allocator,
        home_path: ?[]const u8,
    ) !profile_usage_runtime.InitializeOutcome {
        if (self.profile_usage.isAvailable()) return .available;
        return self.initializeProfileUsage(alloc, home_path);
    }

    pub fn reset(self: *SessionRuntime, alloc: Allocator) void {
        self.clearWebFetchArtifacts();
        self.usage.resetFresh(alloc);
        self.clearPermissionState(alloc);
        self.clearHistory(alloc);
        self.clearContextNotices();
        self.setConversationLanguage(ConversationLanguage.default());
        self.has_stale_shell_handles = false;
    }

    pub fn restore(self: *SessionRuntime, alloc: Allocator, language: ConversationLanguage, history: []const HistoryTurn) !void {
        self.clearWebFetchArtifacts();
        self.usage.resetFresh(alloc);
        self.clearPermissionState(alloc);
        self.clearHistory(alloc);
        self.clearContextNotices();
        self.setConversationLanguage(language);
        self.has_stale_shell_handles = false;

        for (history) |turn| {
            try self.appendHistoryEntry(alloc, turn);
        }
        try self.agent.restoreHistoryConversationState(history);
        self.unversioned_history_len = if (self.agent.history.items.len > 0 and
            isCurrentCompactionCheckpoint(self.agent.history.items[0]))
            0
        else
            self.agent.history.items.len;
    }

    pub fn restoreWithPermissionState(
        self: *SessionRuntime,
        alloc: Allocator,
        language: ConversationLanguage,
        history: []const HistoryTurn,
        permission_state: session_permission_state.State,
    ) !void {
        var permission_copy = try session_permission_state.dupe(
            alloc,
            permission_state,
        );
        errdefer permission_copy.deinit(alloc);
        try self.restore(alloc, language, history);
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
        self.permission_state = permission_copy;
    }

    pub fn snapshotPermissionState(
        self: *SessionRuntime,
        alloc: Allocator,
    ) !session_permission_state.State {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        return session_permission_state.dupe(alloc, self.permission_state);
    }

    pub fn applyPermissionEvent(
        self: *SessionRuntime,
        alloc: Allocator,
        event: session_permission_state.ConfirmedRuleEvent,
    ) !session_permission_state.ApplyStatus {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        const result = try session_permission_state.apply(
            alloc,
            self.permission_state,
            event,
        );
        return switch (result) {
            .applied => |next| blk: {
                self.permission_state.deinit(alloc);
                self.permission_state = next;
                break :blk .applied;
            },
            .stale => .stale,
            .full => .full,
            .invalid => .invalid,
        };
    }

    pub fn replacePermissionStateOwned(
        self: *SessionRuntime,
        alloc: Allocator,
        state: *session_permission_state.State,
    ) void {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
        self.permission_state = state.*;
        state.* = .{};
    }

    fn clearPermissionState(self: *SessionRuntime, alloc: Allocator) void {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
    }

    pub fn configureWebFetchArtifacts(self: *SessionRuntime, alloc: Allocator, session_dir: []const u8) void {
        self.clearWebFetchArtifacts();
        const store = web_fetch_artifacts.Store.init(alloc, session_dir) catch |err| {
            self.web_fetch_artifacts = .{ .unavailable = err };
            return;
        };
        self.web_fetch_artifacts = .{ .store = store };
    }

    pub fn clearWebFetchArtifacts(self: *SessionRuntime) void {
        switch (self.web_fetch_artifacts) {
            .store => |*store| store.deinit(),
            .none, .unavailable => {},
        }
        self.web_fetch_artifacts = .none;
    }

    /// Returns true once for each distinct context notice retained in this live
    /// session's transcript. Canonical text changes make the notice visible again.
    pub fn claimContextNotice(self: *SessionRuntime, alloc: Allocator, notice: []const u8) !bool {
        return self.claimContextNoticeFor(alloc, notice, .transcript);
    }

    /// ACP has no full-transcript viewer, so retaining a notice for the TUI does
    /// not satisfy its separate once-per-session text delivery.
    pub fn claimAcpContextNotice(self: *SessionRuntime, alloc: Allocator, notice: []const u8) !bool {
        return self.claimContextNoticeFor(alloc, notice, .acp);
    }

    fn claimContextNoticeFor(self: *SessionRuntime, alloc: Allocator, notice: []const u8, audience: ContextNoticeAudience) !bool {
        self.context_notice_lock.lockUncancelable(io_mod.getIo());
        defer self.context_notice_lock.unlock(io_mod.getIo());
        const result = try self.context_notice_hashes.getOrPut(
            alloc,
            std.hash.Wyhash.hash(0, notice),
        );
        if (!result.found_existing) result.value_ptr.* = .initEmpty();
        if (result.value_ptr.contains(audience)) return false;
        result.value_ptr.insert(audience);
        return true;
    }

    pub fn clearContextNotices(self: *SessionRuntime) void {
        self.context_notice_lock.lockUncancelable(io_mod.getIo());
        defer self.context_notice_lock.unlock(io_mod.getIo());
        self.context_notice_hashes.clearRetainingCapacity();
    }

    pub fn webFetchArtifactStore(self: *SessionRuntime) ?*web_fetch_artifacts.Store {
        return switch (self.web_fetch_artifacts) {
            .store => |*store| store,
            .none, .unavailable => null,
        };
    }

    pub fn webFetchArtifactError(self: *SessionRuntime) ?anyerror {
        return switch (self.web_fetch_artifacts) {
            .unavailable => |err| err,
            .none, .store => null,
        };
    }

    pub fn clearHistory(self: *SessionRuntime, alloc: Allocator) void {
        self.agent.clearHistory(alloc);
        self.unversioned_history_len = 0;
    }

    pub fn historyLen(self: *const SessionRuntime) usize {
        return self.agent.history.items.len;
    }

    pub fn unversionedHistoryEnd(self: *const SessionRuntime) usize {
        return self.unversioned_history_len;
    }

    pub fn hasContextToCompact(self: *const SessionRuntime) bool {
        for (self.agent.history.items) |turn| {
            if (turn != .compacted_summary) return true;
        }
        return false;
    }

    pub fn snapshotHistory(self: *const SessionRuntime, alloc: Allocator) ![]HistoryTurn {
        return self.agent.snapshotHistory(alloc);
    }

    pub fn snapshotImageCatalog(
        self: *const SessionRuntime,
        alloc: Allocator,
        current_images: []const ImageAttachment,
    ) ![]ImageAttachment {
        return collect_image_catalog(alloc, self.agent.history.items, current_images);
    }

    pub fn snapshotContextHistory(self: *const SessionRuntime, alloc: Allocator) ![]HistoryTurn {
        return snapshotOwnedContextHistory(
            alloc,
            self.agent.history.items,
        );
    }

    pub fn appendHistoryEntry(self: *SessionRuntime, alloc: Allocator, turn: HistoryTurn) !void {
        const prepared = try self.prepareHistoryEntry(alloc, turn);
        self.commitPreparedHistoryEntry(alloc, prepared);
    }

    pub fn prepareHistoryEntry(
        self: *SessionRuntime,
        alloc: Allocator,
        turn: HistoryTurn,
    ) !HistoryTurn {
        try self.agent.history.ensureUnusedCapacity(alloc, 1);
        return dupeHistoryTurn(alloc, turn);
    }

    pub fn commitPreparedHistoryEntry(
        self: *SessionRuntime,
        alloc: Allocator,
        turn: HistoryTurn,
    ) void {
        if (isCurrentCompactionCheckpoint(turn)) {
            self.agent.clearHistory(alloc);
            self.unversioned_history_len = 0;
        }
        self.agent.history.appendAssumeCapacity(turn);
        self.agent.fresh = false;
    }

    /// Takes ownership of a fully prepared replacement only after durable commit.
    pub fn commitCompactedHistory(self: *SessionRuntime, alloc: Allocator, history: []HistoryTurn) void {
        const uncertain = self.unversioned_history_len != 0;
        self.agent.clearHistory(alloc);
        self.agent.history.deinit(alloc);
        self.agent.history = std.ArrayList(HistoryTurn).fromOwnedSlice(history);
        self.agent.fresh = false;
        self.unversioned_history_len = if (uncertain) history.len else 0;
    }

    pub fn appendAssistantHistoryTurn(self: *SessionRuntime, alloc: Allocator, user: []const u8, assistant: []const u8) !void {
        const turn = try makeAssistantTurn(alloc, user, assistant);
        var owns_turn = true;
        errdefer if (owns_turn) freeHistoryTurn(alloc, turn);

        try self.agent.history.append(alloc, turn);
        owns_turn = false;
    }

    pub fn appendHistoryChatMessages(
        alloc: Allocator,
        messages: *std.ArrayList(core_types.ChatMessage),
        history: []const HistoryTurn,
    ) !void {
        try appendHistoryChatMessagesImpl(alloc, messages, history);
    }

    pub fn setConversationLanguageFromUserMessage(self: *SessionRuntime, text: []const u8) void {
        const fallback = self.languageSnapshot();
        self.setConversationLanguage(inferConversationLanguage(text, fallback));
    }

    pub fn languageSnapshot(self: *const SessionRuntime) ConversationLanguage {
        const mutable: *SessionRuntime = @constCast(self);
        mutable.language_lock.lockUncancelable(io_mod.getIo());
        defer mutable.language_lock.unlock(io_mod.getIo());
        return mutable.conversation_language;
    }

    pub fn lastAssistantReply(self: *const SessionRuntime) ?[]const u8 {
        var i = self.agent.history.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.agent.history.items[i]) {
                .assistant => |entry| {
                    if (entry.assistant.len > 0) return entry.assistant;
                },
                else => {},
            }
        }
        return null;
    }

    pub fn lastSummary(self: *const SessionRuntime) ?[]const u8 {
        var index = self.agent.history.items.len;
        while (index > 0) {
            index -= 1;
            if (self.agent.history.items[index] == .compacted_summary) {
                return self.agent.history.items[index].compacted_summary.summary;
            }
        }
        return null;
    }
    fn setConversationLanguage(self: *SessionRuntime, language: ConversationLanguage) void {
        self.language_lock.lockUncancelable(io_mod.getIo());
        defer self.language_lock.unlock(io_mod.getIo());
        self.conversation_language = language;
    }
};

fn appendHistoryCopies(
    alloc: Allocator,
    destination: *std.ArrayList(HistoryTurn),
    history: []const HistoryTurn,
) !void {
    try destination.ensureUnusedCapacity(alloc, history.len);
    for (history) |turn| {
        const copy = try dupeHistoryTurn(alloc, turn);
        destination.appendAssumeCapacity(copy);
    }
}

/// Builds an independently owned prompt-history snapshot from canonical history.
pub fn snapshotOwnedContextHistory(
    alloc: Allocator,
    canonical_history: []const HistoryTurn,
) ![]HistoryTurn {
    var copy: std.ArrayList(HistoryTurn) = .empty;
    errdefer {
        for (copy.items) |turn| freeHistoryTurn(alloc, turn);
        copy.deinit(alloc);
    }
    try appendHistoryCopies(alloc, &copy, canonical_history);
    return copy.toOwnedSlice(alloc);
}

/// Borrows payloads. Only descriptors and rebased steering are arena-owned.
pub fn contextHistoryRange(
    arena: Allocator,
    history: []const HistoryTurn,
    start: core_types.ContextHistoryCut,
    end: ?core_types.ContextHistoryCut,
) ![]HistoryTurn {
    var view: std.ArrayList(HistoryTurn) = .empty;
    var raw_index: usize = 0;
    for (history) |original| {
        if (original == .compacted_summary) continue;
        const index = raw_index;
        raw_index += 1;
        if (index < start.turns) continue;
        if (end) |limit| {
            if (index > limit.turns or (index == limit.turns and limit.tool_steps == 0 and limit.steering == 0)) break;
        }
        var turn = original;
        const execution = switch (turn) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => unreachable,
        };
        const first_step = if (index == start.turns) start.tool_steps else 0;
        const first_steering = if (index == start.turns) start.steering else 0;
        const partial_end = if (end) |limit| index == limit.turns else false;
        const last_step = if (partial_end) end.?.tool_steps else execution.tool_steps.len;
        const last_steering = if (partial_end) end.?.steering else execution.steering.len;
        if (first_step > last_step or last_step > execution.tool_steps.len or
            first_steering > last_steering or last_steering > execution.steering.len)
            return error.InvalidContextHistoryStart;
        execution.tool_steps = execution.tool_steps[first_step..last_step];
        execution.steering = execution.steering[first_steering..last_steering];
        var first_review: usize = 0;
        while (first_review < execution.cot_reviews.len and execution.cot_reviews[first_review].after_tool_step_count < first_step) : (first_review += 1) {}
        var last_review = first_review;
        while (last_review < execution.cot_reviews.len and (!partial_end or execution.cot_reviews[last_review].after_tool_step_count < last_step)) : (last_review += 1) {}
        execution.cot_reviews = execution.cot_reviews[first_review..last_review];
        if (first_step > 0 and execution.cot_reviews.len > 0) {
            execution.cot_reviews = try arena.dupe(core_types.PersistedCotReview, execution.cot_reviews);
            for (execution.cot_reviews) |*item| item.after_tool_step_count -= first_step;
        }
        if (first_step > 0 and execution.steering.len > 0) {
            execution.steering = try arena.dupe(core_types.PersistedSteering, execution.steering);
            for (execution.steering) |*item| {
                if (item.after_tool_step_count < first_step) return error.InvalidContextHistoryStart;
                item.after_tool_step_count -= first_step;
            }
        }
        if (partial_end) {
            execution.files = &.{};
            execution.turn_summary = null;
            execution.checklist = null;
            switch (turn) {
                .assistant => |*entry| {
                    entry.assistant = @constCast("");
                    entry.provider_replay = null;
                },
                .interrupted => |*entry| {
                    entry.assistant = null;
                    entry.tool_call = null;
                    entry.completed_tool_names = &.{};
                    entry.cancelled_command = null;
                },
                .compacted_summary => unreachable,
            }
        }
        try view.append(arena, turn);
    }
    return view.toOwnedSlice(arena);
}

pub fn prepareCompactedHistory(
    alloc: Allocator,
    history: []const HistoryTurn,
    summary: CompactedSummaryHistoryTurn,
    cut: core_types.ContextHistoryCut,
) ![]HistoryTurn {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const retained = try contextHistoryRange(arena_state.allocator(), history, cut, null);
    var next: std.ArrayList(HistoryTurn) = .empty;
    errdefer {
        for (next.items) |turn| freeHistoryTurn(alloc, turn);
        next.deinit(alloc);
    }
    try next.ensureTotalCapacity(alloc, retained.len + 1);
    var checkpoint = summary;
    checkpoint.retained_turn_count = retained.len;
    checkpoint.retained_active_tool_steps = 0;
    next.appendAssumeCapacity(try dupeHistoryTurn(alloc, .{ .compacted_summary = checkpoint }));
    for (retained) |turn| {
        var view = turn;
        // A compaction checkpoint starts a fresh prefix. Retained historical
        // turns must not resurrect the pre-checkpoint pin when resumed.
        const execution = switch (view) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => unreachable,
        };
        execution.conversation_pins = null;
        next.appendAssumeCapacity(try dupeHistoryTurn(alloc, view));
    }
    return next.toOwnedSlice(alloc);
}

test "retained context history replacement is allocation-failure atomic" {
    const Fixture = struct {
        fn run(alloc: Allocator) !void {
            const replay = core_types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"retained\"}]" };
            const source = [_]HistoryTurn{
                .{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older reply") } },
                .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent reply"), .provider_replay = replay } },
            };
            const prepared = try prepareCompactedHistory(alloc, &source, .{
                .summary = @constCast("<context_handoff>older facts</context_handoff>"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            }, .{ .turns = 1 });
            defer freeHistoryTurnSlice(alloc, prepared);
            try std.testing.expectEqual(@as(usize, 2), prepared.len);
            try std.testing.expectEqualStrings("recent reply", prepared[1].assistant.assistant);
            try std.testing.expectEqualStrings(replay.parts_json, prepared[1].assistant.provider_replay.?.parts_json);
            try std.testing.expectEqualStrings("older reply", source[0].assistant.assistant);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.run, .{});
}

/// Frees an owned image attachment slice and each attachment field.
pub fn freeImageAttachmentSlice(alloc: Allocator, attachments: []ImageAttachment) void {
    for (attachments) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    }
    if (attachments.len > 0) mem_utils.free(alloc, attachments);
}
/// Frees an owned history slice; callers pass slices returned by session helpers.
pub fn freeHistoryTurnSlice(alloc: Allocator, turns: []HistoryTurn) void {
    for (turns) |turn| freeHistoryTurn(alloc, turn);
    if (turns.len > 0) mem_utils.free(alloc, turns);
}

/// Independent root admissions must never borrow a mutable agent history.
pub fn dupeHistoryTurnSlice(alloc: Allocator, turns: []const HistoryTurn) ![]HistoryTurn {
    if (turns.len == 0) return &.{};
    const result = try alloc.alloc(HistoryTurn, turns.len);
    var copied: usize = 0;
    errdefer {
        for (result[0..copied]) |turn| freeHistoryTurn(alloc, turn);
        alloc.free(result);
    }
    for (turns, 0..) |turn, index| {
        result[index] = try dupeHistoryTurn(alloc, turn);
        copied += 1;
    }
    return result;
}
/// Deep-copies an image attachment slice; caller owns the returned slice and frees with freeImageAttachmentSlice.
pub fn dupeImageAttachmentSlice(alloc: Allocator, attachments: []const ImageAttachment) ![]ImageAttachment {
    if (attachments.len == 0) return &.{};
    const copy = try alloc.alloc(ImageAttachment, attachments.len);
    errdefer mem_utils.free(alloc, copy);
    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            core_types.freeImageAttachment(alloc, copy[i]);
        }
    }
    for (attachments, 0..) |attachment, i| {
        copy[i] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    return copy;
}
fn dupeImageAttachment(alloc: Allocator, src: ImageAttachment) !ImageAttachment {
    const path = try mem_utils.dupe(alloc, src.path);
    errdefer mem_utils.free(alloc, path);
    const media_type = try mem_utils.dupe(alloc, src.media_type);
    errdefer mem_utils.free(alloc, media_type);
    const snapshot_path = if (src.snapshot_path) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (snapshot_path) |value| mem_utils.free(alloc, value);
    const snapshot_sha256 = if (src.snapshot_sha256) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    return .{
        .id = src.id,
        .path = path,
        .media_type = media_type,
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = snapshot_sha256,
    };
}
/// Deep-copies one history turn; caller owns the returned turn and frees with freeHistoryTurn.
pub const dupeHistoryTurn = core_types.dupeHistoryTurn;

/// Builds one owned assistant history turn; caller frees with freeHistoryTurn.
pub fn makeAssistantTurn(alloc: Allocator, user_text: []const u8, assistant_text: []const u8) !HistoryTurn {
    const user_copy = try mem_utils.dupe(alloc, user_text);
    errdefer mem_utils.free(alloc, user_copy);
    const assistant_copy = try mem_utils.dupe(alloc, assistant_text);
    errdefer mem_utils.free(alloc, assistant_copy);
    return .{ .assistant = .{
        .user = .{ .text = user_copy, .images = &.{} },
        .assistant = assistant_copy,
    } };
}

test "unavailable profile usage keeps reconciled generation pending in host runtime" {
    const alloc = std.testing.allocator;
    const Checkpoint = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: session_usage.Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var checkpoint = Checkpoint{};
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(
        profile_usage_runtime.InitializeOutcome.unavailable,
        try runtime.initializeProfileUsage(alloc, null),
    );
    runtime.attachProfileUsagePublisher(alloc);
    runtime.usage.configureCheckpointSink(.{
        .context = &checkpoint,
        .allocator = alloc,
        .persist = Checkpoint.persist,
    });

    const sequence = try runtime.usage.reserveInvocation(.general);
    try runtime.usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try runtime.usage.applyGeneration(alloc, .general, .{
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

    var snapshot = try runtime.usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(session_usage.Availability.pending, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 1), snapshot.pending.len);
    try std.testing.expectEqual(@as(u64, 0), snapshot.input_tokens);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.calls);
}

test "readable profile usage does not attach publishers or flush recovery" {
    const alloc = std.testing.allocator;
    const Checkpoint = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: session_usage.Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var checkpoint = Checkpoint{};
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(
        profile_usage_runtime.InitializeOutcome.available,
        try runtime.initializeProfileUsage(alloc, home),
    );
    runtime.usage.configureCheckpointSink(.{
        .context = &checkpoint,
        .allocator = alloc,
        .persist = Checkpoint.persist,
    });

    const sequence = try runtime.usage.reserveInvocation(.general);
    try runtime.usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try runtime.usage.applyGeneration(alloc, .general, .{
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

    const checkpoint_calls = checkpoint.calls;
    try std.testing.expectEqual(
        profile_usage_runtime.InitializeOutcome.available,
        try runtime.ensureProfileUsageReadable(alloc, home),
    );
    var saved = try runtime.usage.snapshot(alloc);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), saved.publication_backlog.len);
    try std.testing.expectEqual(checkpoint_calls, checkpoint.calls);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io_mod.getIo(), ".reirin/usage.jsonl", .{}),
    );
}

pub fn appendHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
) !void {
    try appendHistoryChatMessagesImpl(alloc, messages, history);
}

/// Projects the latest current checkpoint and its suffix for semantic
/// compaction. Without a current checkpoint, projects raw canonical turns and
/// returns the message boundary whose result provenance remains uncertain.
pub fn appendCompactionHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    uncertain_history_count: usize,
) !usize {
    var checkpoint_index: ?usize = null;
    for (history, 0..) |turn, index| {
        if (isCurrentCompactionCheckpoint(turn)) checkpoint_index = index;
    }
    if (checkpoint_index) |start| {
        const boundary = @max(start, @min(uncertain_history_count, history.len));
        try appendHistoryChatMessagesImpl(alloc, messages, history[start..boundary]);
        const uncertain_message_count = messages.items.len;
        try appendHistoryChatMessagesImpl(alloc, messages, history[boundary..]);
        return uncertain_message_count;
    }

    const boundary = @min(uncertain_history_count, history.len);
    for (history[0..boundary], 0..) |turn, index| {
        if (turn == .compacted_summary) continue;
        try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
    }
    const uncertain_message_count = messages.items.len;
    for (history[boundary..], boundary..) |turn, index| {
        if (turn == .compacted_summary) continue;
        try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
    }
    return uncertain_message_count;
}

fn isCurrentCompactionCheckpoint(turn: HistoryTurn) bool {
    return switch (turn) {
        .compacted_summary => |entry| std.mem.startsWith(
            u8,
            entry.summary,
            core_types.context_handoff_open,
        ),
        else => false,
    };
}

/// Projects the active model window from one complete canonical snapshot.
/// New checkpoints may retain raw turns immediately before the appended
/// checkpoint; those turns are emitted after the checkpoint without
/// duplicating them in canonical storage. An interrupted turn has one
/// projection, fixed by its stored entry, whatever kind of prompt follows it:
/// a steering continuation appends its own message after it, so the bytes of
/// earlier requests stay a prefix of later ones.
pub fn appendActiveContextHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    context_history_start: usize,
) !void {
    _ = try appendActiveContextHistoryChatMessagesWithRetainedEnd(
        alloc,
        messages,
        history,
        context_history_start,
    );
}

/// Projects the active model window and returns the message end index covering
/// pre-compaction retained tail messages immediately following the checkpoint
/// (0 when no compaction tail crossed a checkpoint boundary).
pub fn appendActiveContextHistoryChatMessagesWithRetainedEnd(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    context_history_start: usize,
) !usize {
    if (context_history_start > history.len) {
        return error.InvalidContextHistoryStart;
    }
    if (context_history_start == 0) {
        if (history.len == 0 or history[0] != .compacted_summary) {
            try appendHistoryChatMessagesImpl(alloc, messages, history);
            return 0;
        }
        const checkpoint = history[0].compacted_summary;
        if (checkpoint.retained_turn_count == 0 and checkpoint.retained_active_tool_steps == 0) {
            try appendHistoryChatMessagesImpl(alloc, messages, history);
            return 0;
        }
        try appendHistoryChatMessagesImpl(alloc, messages, history[0..1]);
        var retained_end: usize = 0;
        var retained_turns_remaining = checkpoint.retained_turn_count;
        var retained_active_steps = checkpoint.retained_active_tool_steps;
        for (history[1..], 1..) |turn, index| {
            if (turn == .compacted_summary) {
                try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
                continue;
            }
            if (retained_turns_remaining > 0) {
                try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
                retained_turns_remaining -= 1;
                retained_end = messages.items.len;
            } else if (retained_active_steps > 0) {
                try appendHistoryTurnWithRetainedSteps(
                    alloc,
                    messages,
                    turn,
                    retained_active_steps,
                    &retained_end,
                );
                retained_active_steps = 0;
            } else {
                try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
            }
        }
        return retained_end;
    }
    if (context_history_start == history.len or
        history[context_history_start] != .compacted_summary)
    {
        return error.InvalidContextHistoryStart;
    }
    const checkpoint = history[context_history_start].compacted_summary;
    var raw_before: usize = 0;
    for (history[0..context_history_start]) |turn| {
        if (turn != .compacted_summary) raw_before += 1;
    }
    if (checkpoint.removed_turn_count > raw_before) {
        return error.InvalidContextHistoryStart;
    }
    const retained_count = raw_before - checkpoint.removed_turn_count;
    try appendHistoryChatMessagesImpl(
        alloc,
        messages,
        history[context_history_start .. context_history_start + 1],
    );
    var retained_end: usize = 0;
    if (retained_count > 0) {
        var retained_start = context_history_start;
        var remaining = retained_count;
        while (retained_start > 0 and remaining > 0) {
            retained_start -= 1;
            if (history[retained_start] != .compacted_summary) remaining -= 1;
        }
        for (history[retained_start..context_history_start], retained_start..) |turn, index| {
            if (turn == .compacted_summary) continue;
            try appendHistoryChatMessagesImpl(
                alloc,
                messages,
                history[index .. index + 1],
            );
        }
        retained_end = messages.items.len;
    }
    var retained_active_steps = checkpoint.retained_active_tool_steps;
    for (history[context_history_start + 1 ..], context_history_start + 1..) |turn, index| {
        if (turn != .compacted_summary and retained_active_steps > 0) {
            try appendHistoryTurnWithRetainedSteps(
                alloc,
                messages,
                turn,
                retained_active_steps,
                &retained_end,
            );
            retained_active_steps = 0;
        } else {
            try appendHistoryChatMessagesImpl(alloc, messages, history[index .. index + 1]);
        }
    }
    return retained_end;
}

pub fn rawHistoryTurnCount(history: []const HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| if (turn != .compacted_summary) {
        count += 1;
    };
    return count;
}

pub fn retainedHistoryTurnCountForMessageTail(
    alloc: Allocator,
    history: []const HistoryTurn,
    wanted_messages: usize,
) !usize {
    if (wanted_messages == 0) return 0;
    var remaining = wanted_messages;
    var retained_turns: usize = 0;
    var index = history.len;
    while (index > 0 and remaining > 0) {
        index -= 1;
        if (history[index] == .compacted_summary) continue;
        var projected: std.ArrayList(core_types.ChatMessage) = .empty;
        defer projected.deinit(alloc);
        try appendHistoryChatMessagesImpl(
            alloc,
            &projected,
            history[index .. index + 1],
        );
        retained_turns += 1;
        remaining -|= projected.items.len;
    }
    return retained_turns;
}

pub const RetainedHistoryTail = struct {
    turn_count: usize,
    message_count: usize,
};

pub fn retainedHistoryTailForMessageCount(
    alloc: Allocator,
    history: []const HistoryTurn,
    wanted_messages: usize,
) !RetainedHistoryTail {
    const turn_count = try retainedHistoryTurnCountForMessageTail(
        alloc,
        history,
        wanted_messages,
    );
    if (turn_count == 0) return .{ .turn_count = 0, .message_count = 0 };
    if (turn_count == rawHistoryTurnCount(history)) {
        return .{ .turn_count = 0, .message_count = 0 };
    }

    var retained_start = history.len;
    var remaining = turn_count;
    while (retained_start > 0 and remaining > 0) {
        retained_start -= 1;
        if (history[retained_start] != .compacted_summary) remaining -= 1;
    }

    var projected: std.ArrayList(core_types.ChatMessage) = .empty;
    defer projected.deinit(alloc);
    _ = try appendCompactionHistoryChatMessages(
        alloc,
        &projected,
        history[retained_start..],
        0,
    );
    return .{
        .turn_count = turn_count,
        .message_count = projected.items.len,
    };
}

test "retained compaction tail expands requested messages to complete raw turns" {
    const alloc = std.testing.allocator;
    var calls = [_]core_types.ToolCall{.{
        .id = @constCast("tail-call"),
        .name = @constCast("terminal"),
        .arguments_json = @constCast("{\"action\":\"exec\",\"command\":\"printf tail\"}"),
    }};
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("tail-call"),
        .tool_name = @constCast("terminal"),
        .status = .success,
        .output = @constCast("tail result"),
        .output_bytes = 11,
        .stored_output_bytes = 11,
    }};
    var steps = [_]core_types.ToolExecutionStep{.{
        .assistant = @constCast("running"),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("older raw user") },
            .assistant = @constCast("older raw assistant"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("older summary"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("run the tail command") },
            .assistant = @constCast("tail complete"),
            .execution = .{ .tool_steps = &steps },
        } },
    };

    const tail = try retainedHistoryTailForMessageCount(alloc, &history, 2);
    try std.testing.expectEqual(@as(usize, 1), tail.turn_count);
    try std.testing.expectEqual(@as(usize, 4), tail.message_count);

    const only_tail = try retainedHistoryTailForMessageCount(alloc, history[1..], 2);
    try std.testing.expectEqual(@as(usize, 0), only_tail.turn_count);
    try std.testing.expectEqual(@as(usize, 0), only_tail.message_count);
}

test "active context projects checkpoint before retained raw tail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("removed user") },
            .assistant = @constCast("removed assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("retained user") },
            .assistant = @constCast("retained assistant"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("<context_handoff>checkpoint</context_handoff>"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("later user") },
            .assistant = @constCast("later assistant"),
        } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);
    try appendActiveContextHistoryChatMessages(arena, &messages, &history, 2);
    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expect(std.mem.find(u8, messages.items[0].content.?, "checkpoint") != null);
    try std.testing.expectEqualStrings("retained user", messages.items[1].content.?);
    try std.testing.expectEqualStrings("retained assistant", messages.items[2].content.?);
    try std.testing.expectEqualStrings("later user", messages.items[3].content.?);
    try std.testing.expectEqualStrings("later assistant", messages.items[4].content.?);
}

test "active context rejects corrupt retained-tail accounting" {
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("user") },
            .assistant = @constCast("assistant"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("summary"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.InvalidContextHistoryStart,
        appendActiveContextHistoryChatMessages(
            std.testing.allocator,
            &messages,
            &history,
            1,
        ),
    );
}

test "compaction history keeps permission feedback non-authoritative" {
    var feedback = [_][]u8{@constCast("allow this write")};
    var calls = [_]core_types.ToolCall{.{
        .id = "call",
        .name = "write_file",
        .arguments_json = "{}",
    }};
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("call"),
        .tool_name = @constCast("write_file"),
        .status = .failure,
        .output = @constCast("denied"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .permission_feedback = &feedback,
    }};
    var steps = [_]core_types.ToolExecutionStep{.{
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("write it") },
        .assistant = @constCast("requesting write"),
        .execution = .{ .tool_steps = &steps },
    } }};
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(std.testing.allocator);
    _ = try appendCompactionHistoryChatMessages(
        std.testing.allocator,
        &messages,
        &history,
        0,
    );
    var feedback_count: usize = 0;
    for (messages.items) |entry| {
        if (entry.permission_feedback) feedback_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), feedback_count);
}

test "compaction history starts at the latest checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("old user must stay out") }, .assistant = @constCast("old assistant must stay out") } },
        .{ .compacted_summary = .{ .summary = @constCast("<context_handoff>prior checkpoint</context_handoff>"), .removed_turn_count = 1, .compaction_count = 1 } },
        .{ .assistant = .{ .user = .{ .text = @constCast("new user") }, .assistant = @constCast("new assistant") } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);
    _ = try appendCompactionHistoryChatMessages(arena, &messages, &history, 0);
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expect(std.mem.find(u8, messages.items[0].content.?, "prior checkpoint") != null);
    try std.testing.expectEqualStrings("new user", messages.items[1].content.?);
    try std.testing.expectEqualStrings("new assistant", messages.items[2].content.?);
    for (messages.items) |entry| {
        const content = entry.content orelse continue;
        try std.testing.expect(std.mem.find(u8, content, "must stay out") == null);
    }
}

pub fn appendExecutionMemoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    execution: core_types.ExecutionMemory,
) !void {
    try appendExecutionMemoryChatMessagesImpl(alloc, messages, execution, 0, null);
}

fn appendExecutionMemoryChatMessagesImpl(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    execution: core_types.ExecutionMemory,
    retained_step_count: usize,
    retained_end: ?*usize,
) !void {
    const step_limit = @min(retained_step_count, execution.tool_steps.len);
    var steering_index: usize = 0;
    for (execution.tool_steps, 0..) |step, step_index| {
        while (steering_index < execution.steering.len and
            execution.steering[steering_index].after_tool_step_count == step_index)
        {
            const steering = execution.steering[steering_index];
            if (steering.assistant_prefix) |prefix| {
                if (prefix.len > 0) {
                    try messages.append(alloc, .{ .role = .assistant, .content = prefix, .created_at_ms = steering.assistant_prefix_created_at_ms });
                }
            }
            try messages.append(alloc, try restoredSteeringChatMessage(alloc, steering));
            steering_index += 1;
        }
        if (step.tool_calls.len == 0 and step.provider_replay == null and step.assistant == null) {
            if (step_limit > 0 and step_index + 1 == step_limit) {
                if (retained_end) |out| out.* = messages.items.len;
            }
            continue;
        }
        try messages.append(alloc, .{
            .role = .assistant,
            .content = step.assistant,
            .created_at_ms = step.assistant_created_at_ms,
            .tool_step_created_at_ms = step.created_at_ms,
            .tool_calls = step.tool_calls,
            .provider_replay = step.provider_replay,
            .standalone_response = step.tool_calls.len == 0,
        });
        for (step.tool_results) |result| {
            try messages.append(alloc, .{
                .role = .tool,
                .content = result.output,
                .tool_call_id = result.tool_call_id,
                .tool_name = result.tool_name,
                .tool_result_status = result.status,
                .tool_result_memory = toolResultMemory(result),
            });
        }
        for (step.tool_results) |result| {
            for (result.permission_feedback) |feedback| {
                try messages.append(alloc, .{
                    .role = .user,
                    .content = feedback,
                    .permission_feedback = true,
                });
            }
        }
        if (step_limit > 0 and step_index + 1 == step_limit) {
            if (retained_end) |out| out.* = messages.items.len;
        }
    }
    while (steering_index < execution.steering.len) : (steering_index += 1) {
        const steering = execution.steering[steering_index];
        if (steering.assistant_prefix) |prefix| {
            if (prefix.len > 0) {
                try messages.append(alloc, .{ .role = .assistant, .content = prefix, .created_at_ms = steering.assistant_prefix_created_at_ms });
            }
        }
        try messages.append(alloc, try restoredSteeringChatMessage(alloc, steering));
    }
    // File evidence is derived when the turn is saved and was never part of
    // the turn's own requests; it follows everything they sent so the next
    // request repeats those bytes unchanged.
    if (execution.files.len > 0) {
        const text = try formatExecutionFileContext(alloc, execution.files);
        errdefer mem_utils.free(alloc, text);
        try messages.append(alloc, .{ .role = .user, .content = text });
    }
}

/// Steering comes from whoever drives this session, so compaction keeps it as
/// user text rather than a generated notice. Empty entries only mark a
/// checkpoint boundary. Host reminders restore as host-marked user messages
/// that carry no authority. Envelopes are allocated from the projection arena;
/// the authority lane continues to borrow only the raw persisted text.
fn restoredSteeringChatMessage(alloc: Allocator, steering: core_types.PersistedSteering) !core_types.ChatMessage {
    if (steering.host_reminder) |meta| return .{
        .role = .user,
        .content = steering.text,
        .created_at_ms = steering.created_at_ms,
        .presentation_id = steering.presentation_id,
        .host_continuation = true,
        .host_reminder = meta,
        .host_reminder_notice = steering.host_reminder_notice,
    };
    const text = steering.text;
    return .{
        .role = .user,
        .content = try core_types.steeringModelText(alloc, text, steering.delivery),
        .created_at_ms = steering.created_at_ms,
        .presentation_id = steering.presentation_id,
        .restored_steering = true,
        .steering_delivery = steering.delivery,
        .root_user_steering = if (steering.root_user_authority) text else null,
        .context_origin = if (text.len > 0) .user_turn else .ordinary,
    };
}

fn toolResultMemory(result: core_types.PersistedToolResult) core_types.ToolResultMemory {
    return .{
        .review_feedback = result.review_feedback,
        .native = result.native,
        .tool_images = result.tool_images,
        .tool_image_handle = result.tool_image_handle,
        .output_handle = result.output_handle,
        .preview = result.preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .committed_file_presentation = result.committed_file_presentation,
        .command_output_replay = result.command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
    };
}

fn appendHistoryTurnWithRetainedSteps(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    turn: HistoryTurn,
    retained_step_count: usize,
    retained_end: *usize,
) !void {
    switch (turn) {
        .compacted_summary => unreachable,
        .assistant => |entry| {
            try messages.append(alloc, .{ .role = .user, .content = try core_types.userTurnMessageText(alloc, entry.user), .images = entry.user.images, .host_continuation = entry.user.host_continuation, .context_origin = .user_turn });
            try appendExecutionMemoryChatMessagesImpl(alloc, messages, entry.execution, retained_step_count, retained_end);
            if (entry.assistant.len > 0 or entry.provider_replay != null) {
                try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant, .created_at_ms = entry.assistant_created_at_ms, .provider_replay = entry.provider_replay });
            }
        },
        .interrupted => |entry| {
            try messages.append(alloc, .{ .role = .user, .content = try core_types.userTurnMessageText(alloc, entry.user), .images = entry.user.images, .host_continuation = entry.user.host_continuation, .context_origin = .user_turn });
            try appendExecutionMemoryChatMessagesImpl(alloc, messages, entry.execution, retained_step_count, retained_end);
            if (entry.tool_call) |tool_call| {
                const assistant_content = try formatInterruptedAssistantToolContent(alloc, entry);
                const calls = try alloc.alloc(core_types.ToolCall, 1);
                calls[0] = try core_types.dupeToolCall(alloc, tool_call);
                try messages.append(alloc, .{ .role = .assistant, .content = assistant_content, .created_at_ms = entry.assistant_created_at_ms, .tool_calls = calls });
                const tool_output = try formatInterruptedToolOutput(alloc, entry);
                try messages.append(alloc, .{
                    .role = .tool,
                    .content = tool_output,
                    .tool_call_id = tool_call.id,
                    .tool_name = tool_call.name,
                    .tool_result_status = .failure,
                    .tool_result_memory = .{
                        .native = if (tool_call.native) |native| .{ .kind = native.kind } else null,
                        .output_bytes = tool_output.len,
                        .stored_output_bytes = tool_output.len,
                        .truncated = false,
                    },
                });
            } else {
                const assistant_content = try formatInterruptedAssistantClosedContent(alloc, entry);
                try messages.append(alloc, .{ .role = .assistant, .content = assistant_content, .created_at_ms = entry.assistant_created_at_ms });
            }
            const text = try mem_utils.dupe(alloc, interrupted_turn_context);
            errdefer mem_utils.free(alloc, text);
            try messages.append(alloc, .{ .role = .user, .content = text });
        },
    }
}

/// Every interrupted turn projects as its closed form (assistant closure plus
/// the `<turn_aborted>` note), derived only from the stored entry, so the
/// bytes never depend on which prompt follows it.
fn appendHistoryChatMessagesImpl(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
) !void {
    for (history) |turn| {
        switch (turn) {
            .compacted_summary => |entry| {
                const text = try formatCompactedContinuationMessage(alloc, entry.summary);
                errdefer mem_utils.free(alloc, text);
                try messages.append(alloc, .{
                    .role = .user,
                    .content = text,
                    .images = entry.frames,
                    .context_origin = .handoff,
                    .snapcompact_archive = entry.snapcompact_archive,
                });
            },
            .assistant => |entry| {
                try messages.append(alloc, .{ .role = .user, .content = try core_types.userTurnMessageText(alloc, entry.user), .images = entry.user.images, .host_continuation = entry.user.host_continuation, .context_origin = .user_turn });
                try appendExecutionMemoryChatMessages(alloc, messages, entry.execution);
                if (entry.assistant.len > 0 or entry.provider_replay != null) {
                    try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant, .created_at_ms = entry.assistant_created_at_ms, .provider_replay = entry.provider_replay });
                }
            },
            .interrupted => |entry| {
                try messages.append(alloc, .{ .role = .user, .content = try core_types.userTurnMessageText(alloc, entry.user), .images = entry.user.images, .host_continuation = entry.user.host_continuation, .context_origin = .user_turn });
                try appendExecutionMemoryChatMessages(alloc, messages, entry.execution);
                if (entry.tool_call) |tool_call| {
                    const assistant_content = try formatInterruptedAssistantToolContent(alloc, entry);
                    const calls = try alloc.alloc(core_types.ToolCall, 1);
                    calls[0] = try core_types.dupeToolCall(alloc, tool_call);
                    try messages.append(alloc, .{ .role = .assistant, .content = assistant_content, .created_at_ms = entry.assistant_created_at_ms, .tool_calls = calls });
                    const tool_output = try formatInterruptedToolOutput(alloc, entry);
                    try messages.append(alloc, .{
                        .role = .tool,
                        .content = tool_output,
                        .tool_call_id = tool_call.id,
                        .tool_name = tool_call.name,
                        .tool_result_status = .failure,
                        .tool_result_memory = .{
                            .native = if (tool_call.native) |native| .{ .kind = native.kind } else null,
                            .output_bytes = tool_output.len,
                            .stored_output_bytes = tool_output.len,
                            .truncated = false,
                        },
                    });
                } else {
                    const assistant_content = try formatInterruptedAssistantClosedContent(alloc, entry);
                    try messages.append(alloc, .{ .role = .assistant, .content = assistant_content, .created_at_ms = entry.assistant_created_at_ms });
                }
                const text = try mem_utils.dupe(alloc, interrupted_turn_context);
                errdefer mem_utils.free(alloc, text);
                try messages.append(alloc, .{ .role = .user, .content = text });
            },
        }
    }
}
/// Infers a conversation language tag from text using core's script-counting heuristic.
fn inferConversationLanguage(text: []const u8, fallback: ConversationLanguage) ConversationLanguage {
    const script = language_script.profile(text).script orelse return fallback;
    return switch (script) {
        .japanese => ConversationLanguage.literal("ja"),
        .hangul => ConversationLanguage.literal("ko"),
        .han => ConversationLanguage.literal("und-Hani"),
        .arabic => ConversationLanguage.literal("und-Arab"),
        .hebrew => ConversationLanguage.literal("und-Hebr"),
        .cyrillic => ConversationLanguage.literal("und-Cyrl"),
        .greek => ConversationLanguage.literal("und-Grek"),
        .devanagari => ConversationLanguage.literal("und-Deva"),
        .thai => ConversationLanguage.literal("und-Thai"),
        .latin => ConversationLanguage.literal("und-Latn"),
    };
}

pub fn formatCompactedContinuationMessage(alloc: Allocator, summary: []const u8) ![]u8 {
    return mem_utils.dupe(alloc, summary);
}

pub fn formatExecutionFileContext(alloc: Allocator, files: []const core_types.FileEvidence) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    out.writer.writeAll("Session file evidence from previous tool execution. Re-read stale paths before relying on exact contents:") catch return error.OutOfMemory;
    for (files) |file| {
        out.writer.print("\n- action={s} status={s} path={s}", .{ @tagName(file.action), @tagName(file.status), file.path }) catch return error.OutOfMemory;
        if (file.new_path) |new_path| {
            out.writer.print(" new_path={s}", .{new_path}) catch return error.OutOfMemory;
        }
        if (file.model_view_covers_full_file) {
            out.writer.writeAll(" model_view=full") catch return error.OutOfMemory;
        }
        if (file.stale) {
            out.writer.writeAll(" stale=true") catch return error.OutOfMemory;
        }
        out.writer.print(" tool={s}", .{file.tool_name}) catch return error.OutOfMemory;
    }

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn formatCompletedToolSummary(alloc: Allocator, names: []const []u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    out.writer.print(
        "Interrupted by user after completing {d} tool call{s}: ",
        .{ names.len, if (names.len == 1) "" else "s" },
    ) catch return error.OutOfMemory;
    for (names, 0..) |name, i| {
        if (i > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        out.writer.writeAll(name) catch return error.OutOfMemory;
    }
    out.writer.writeByte('.') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn formatInterruptedAssistantToolContent(alloc: Allocator, entry: InterruptedHistoryTurn) Allocator.Error!?[]u8 {
    const assistant = entry.assistant;
    const has_assistant = assistant != null and assistant.?.len > 0;
    const has_completed_tools = entry.completed_tool_names.len > 0;
    if (!has_assistant and !has_completed_tools) return null;

    if (!has_completed_tools) return @as(?[]u8, try mem_utils.dupe(alloc, assistant.?));

    const summary = try formatCompletedToolSummary(alloc, entry.completed_tool_names);
    var owns_summary = true;
    errdefer if (owns_summary) mem_utils.free(alloc, summary);
    if (!has_assistant) return @as(?[]u8, summary);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print("{s}\n\n{s}", .{ assistant.?, summary }) catch return error.OutOfMemory;
    mem_utils.free(alloc, summary);
    owns_summary = false;
    return @as(?[]u8, out.toOwnedSlice() catch return error.OutOfMemory);
}

fn formatInterruptedAssistantClosedContent(alloc: Allocator, entry: InterruptedHistoryTurn) Allocator.Error![]u8 {
    if (entry.completed_tool_names.len > 0) {
        if (try formatInterruptedAssistantToolContent(alloc, entry)) |text| return text;
    }
    if (entry.assistant) |assistant| {
        if (assistant.len > 0) return formatInterruptedPartialAssistantClosedContent(alloc, assistant);
    }
    return mem_utils.dupe(alloc, interrupted_before_completion_output);
}

fn formatInterruptedPartialAssistantClosedContent(alloc: Allocator, assistant: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ assistant, interrupted_before_completion_output });
}

test "prompt correction original never reaches model history projection" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const correction: core_types.PromptCorrection = .{ .original = "fix teh bug", .edits = &.{.{ .from = "teh", .to = "the" }} };
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("fix the bug"), .correction = correction }, .assistant = @constCast("done") } },
        .{ .interrupted = .{ .user = .{ .text = @constCast("fix the bug"), .correction = correction } } },
    };

    var chat: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena, &chat, &history);
    for (chat.items) |item| {
        if (item.content) |content| try std.testing.expect(std.mem.find(u8, content, "teh") == null);
    }
    try std.testing.expectEqualStrings("fix the bug", chat.items[0].content.?);
}

test "history chat projection preserves host purpose on completed and interrupted turns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const user: UserTurn = .{ .text = @constCast("Report the background result."), .host_continuation = true };
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = user.text }, .assistant = @constCast("User-requested report.") } },
        .{ .assistant = .{ .user = user, .assistant = @constCast("Automatic report.") } },
        .{ .interrupted = .{ .user = user } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendActiveContextHistoryChatMessages(arena, &messages, &history, 0);
    var user_count: usize = 0;
    for (messages.items) |entry| {
        if (entry.role != .user or !std.mem.eql(u8, entry.content orelse "", user.text)) continue;
        try std.testing.expectEqual(user_count != 0, entry.host_continuation);
        user_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), user_count);
}

test "dupeImageAttachment frees path when media_type allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, dupeImageAttachment(failing.allocator(), .{
        .path = @constCast("/tmp/a.png"),
        .media_type = @constCast("image/png"),
    }));
}

test "history projects leading and later summaries as conversation context" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("leading summary"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("old request") },
            .assistant = @constCast("old answer"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("nonleading summary marker"),
            .removed_turn_count = 1,
            .compaction_count = 2,
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("interrupt me") },
            .assistant = @constCast("partial answer"),
        } },
    };

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 7), chat_messages.items.len);
    try std.testing.expectEqual(.user, chat_messages.items[0].role);
    try std.testing.expectEqualStrings(
        "leading summary",
        chat_messages.items[0].content.?,
    );
    try std.testing.expectEqual(.user, chat_messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[3].content.?, "nonleading summary marker") != null);
    try std.testing.expectEqual(.user, chat_messages.items[6].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[6].content.?, "<turn_aborted>") != null);
}

test "resume history projects steering before the final assistant" {
    const alloc = std.testing.allocator;
    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast("use file B instead"), .after_tool_step_count = 0 },
        .{ .text = @constCast("keep the result concise"), .after_tool_step_count = 0 },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("modify file A") },
        .assistant = @constCast("updated file B"),
        .execution = .{ .steering = steering[0..] },
    } }};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 4), chat_messages.items.len);
    const expected_roles = [_]core_types.ChatRole{ .user, .user, .user, .assistant };
    const expected_text = [_][]const u8{
        "modify file A",
        "use file B instead",
        "keep the result concise",
        "updated file B",
    };
    for (chat_messages.items, expected_roles, expected_text) |chat, role, text| {
        try std.testing.expectEqual(role, chat.role);
        try std.testing.expectEqualStrings(text, chat.content.?);
    }
}

test "resume history preserves steering between tool episodes" {
    const alloc = std.testing.allocator;
    var first_calls = [_]ToolCall{.{
        .id = "call_first",
        .name = "read_file",
        .arguments_json = "{\"path\":\"first\"}",
    }};
    var first_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_first"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("first result"),
        .output_bytes = "first result".len,
        .stored_output_bytes = "first result".len,
    }};
    var second_calls = [_]ToolCall{.{
        .id = "call_second",
        .name = "read_file",
        .arguments_json = "{\"path\":\"second\"}",
    }};
    var second_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_second"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("second result"),
        .output_bytes = "second result".len,
        .stored_output_bytes = "second result".len,
    }};
    var steps = [_]ToolExecutionStep{
        .{ .tool_calls = &first_calls, .tool_results = &first_results },
        .{ .tool_calls = &second_calls, .tool_results = &second_results },
    };
    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast("after first"), .after_tool_step_count = 1 },
        .{ .text = @constCast("after second"), .after_tool_step_count = 2 },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("run both") },
        .assistant = @constCast("finished"),
        .execution = .{
            .tool_steps = &steps,
            .steering = &steering,
        },
    } }};

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 8), messages.items.len);
    const expected_roles = [_]core_types.ChatRole{
        .user,
        .assistant,
        .tool,
        .user,
        .assistant,
        .tool,
        .user,
        .assistant,
    };
    for (messages.items, expected_roles) |projected, role| {
        try std.testing.expectEqual(role, projected.role);
    }
    try std.testing.expectEqualStrings("after first", messages.items[3].content.?);
    try std.testing.expectEqualStrings("after second", messages.items[6].content.?);
}

test "resume projection replays assistant tool execution memory before final answer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var calls = [_]ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file contents"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("I'll read it."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/main.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
        .model_view_covers_full_file = true,
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("inspect main") },
        .assistant = @constCast("main wires the app"),
        .execution = .{ .tool_steps = steps[0..], .files = files[0..] },
    } }};

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings("call_read", messages.items[1].tool_calls[0].id);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expectEqualStrings("file contents", messages.items[2].content.?);
    try std.testing.expectEqual(.user, messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, messages.items[3].content.?, "model_view=full") != null);
    try std.testing.expectEqual(.assistant, messages.items[4].role);
    try std.testing.expectEqualStrings("main wires the app", messages.items[4].content.?);
}

test "resume projections omit empty terminal assistant after completed execution" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file contents"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("inspect main") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 3), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expectEqualStrings("call_read", chat_messages.items[1].tool_calls[0].id);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqualStrings("file contents", chat_messages.items[2].content.?);
}

test "resume projections place permission feedback after its tool result" {
    const alloc = std.testing.allocator;
    var feedback = [_][]u8{@constCast("read it after writing")};
    var calls = [_]ToolCall{.{
        .id = "call_feedback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_feedback"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("wrote note.txt"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .permission_feedback = feedback[0..],
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("write a note") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 5), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[3].role);
    try std.testing.expectEqualStrings("read it after writing", chat_messages.items[3].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[4].role);
}

test "resume projections group two tool results before their feedback" {
    const alloc = std.testing.allocator;
    var first_feedback = [_][]u8{@constCast("first command feedback marker")};
    var second_feedback = [_][]u8{@constCast("second command feedback marker")};
    var calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{\"command\":\"printf first\"}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{\"command\":\"printf second\"}" },
    };
    var results = [_]PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_first"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("first command completed"),
            .output_bytes = 23,
            .stored_output_bytes = 23,
            .permission_feedback = first_feedback[0..],
        },
        .{
            .tool_call_id = @constCast("call_second"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("second command completed"),
            .output_bytes = 24,
            .stored_output_bytes = 24,
            .permission_feedback = second_feedback[0..],
        },
    };
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("run both commands") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 7), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[3].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[4].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[5].role);
}

test "active context snapshot preserves large result handles exactly" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);

    var calls = [_]ToolCall{.{
        .id = "call_large",
        .name = "run_command",
        .arguments_json = "{\"command\":\"large\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_large"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast("<tool_result_preview handle=\"result-call_large-abc.txt\">important preview</tool_result_preview>"),
        .output_bytes = 70_000,
        .stored_output_bytes = 70_000,
        .truncated = true,
        .provider_native = false,
        .created_at_ms = 1,
        .output_handle = @constCast("result-call_large-abc.txt"),
        .preview = @constCast("important preview"),
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const old_turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("old") },
        .assistant = @constCast("old answer"),
        .execution = .{ .tool_steps = steps[0..] },
    } };
    try runtime.appendHistoryEntry(alloc, old_turn);
    try runtime.appendAssistantHistoryTurn(alloc, "middle", "middle answer");
    try runtime.appendAssistantHistoryTurn(alloc, "latest", "latest answer");

    try std.testing.expectEqual(@as(usize, 3), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "call_large",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "result-call_large-abc.txt",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );

    const context = try runtime.snapshotContextHistory(alloc);
    defer freeHistoryTurnSlice(alloc, context);
    try std.testing.expectEqual(@as(usize, 3), context.len);
    try std.testing.expectEqual(HistoryTurn.assistant, std.meta.activeTag(context[0]));
    try std.testing.expectEqualStrings(
        "result-call_large-abc.txt",
        context[0].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );
    try std.testing.expectEqualStrings(
        "important preview",
        context[0].assistant.execution.tool_steps[0].tool_results[0].preview.?,
    );
}

test "interrupted history projects marker and aborted tool result" {
    const alloc = std.testing.allocator;
    const replay_sentinel = "PRESENTATION_REPLAY_SENTINEL.bin";
    const artifact_sentinel = "PRESENTATION_ARTIFACT_SENTINEL.log";
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("run a command") },
        .tool_call = .{
            .id = "call-command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"slow\"}",
        },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = replay_sentinel,
                .framed_bytes = 42,
            } },
            .command_artifact_handle = artifact_sentinel,
        },
    } }};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 4), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqualStrings("run a command", chat_messages.items[0].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expect(chat_messages.items[1].content == null);
    try std.testing.expectEqual(@as(usize, 1), chat_messages.items[1].tool_calls.len);
    try std.testing.expectEqualStrings("call-command", chat_messages.items[1].tool_calls[0].id);
    try std.testing.expectEqualStrings("run_command", chat_messages.items[1].tool_calls[0].name);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expect(
        std.mem.find(u8, chat_messages.items[2].content.?, aborted_tool_output) != null,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, chat_messages.items[2].content.?, replay_sentinel),
    );
    try std.testing.expectEqualStrings("call-command", chat_messages.items[2].tool_call_id.?);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[3].content.?, "<turn_aborted>") != null);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[3].content.?, "Do not continue") != null);
    for (chat_messages.items) |entry| {
        if (entry.content) |content| {
            try std.testing.expect(std.mem.find(u8, content, artifact_sentinel) == null);
        }
    }
}

test "interrupted tool diagnostics remain complete for compaction" {
    const compaction = @import("../agent/runtime/context_compaction.zig");
    const replay_handle = "cancelled-output.bin";
    const oversized_handle = "h" ** 129;
    const presentations = [_]?CancelledCommandPresentation{
        null,
        .{},
        .{ .output_replay = .unavailable },
        .{ .output_replay = .{ .available = .{ .handle = replay_handle, .framed_bytes = 42 } } },
        .{ .output_replay = .{ .available = .{ .handle = oversized_handle, .framed_bytes = 42 } } },
    };
    for (presentations, 0..) |presentation, index| {
        for ([_]InterruptedTerminalReason{ .cancelled, .failed }) |reason| {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const alloc = arena_state.allocator();
            const history = [_]HistoryTurn{.{ .interrupted = .{
                .user = .{ .text = @constCast("Stop the current tool.") },
                .tool_call = .{ .id = "cancelled-call", .name = "subagent", .arguments_json = "{}" },
                .cancelled_command = presentation,
                .terminal_reason = reason,
            } }};
            var messages: std.ArrayList(core_types.ChatMessage) = .empty;
            try appendHistoryChatMessagesImpl(alloc, &messages, &history);
            // Compaction must accept the complete diagnostic, not claim the tool completed.
            try compaction.promoteMessageResults(alloc, messages.items, .unavailable, 0);
            const result = messages.items[2];
            try std.testing.expectEqual(.failure, result.tool_result_status.?);
            try std.testing.expectEqualStrings("cancelled-call", result.tool_call_id.?);
            const memory = result.tool_result_memory.?;
            try std.testing.expectEqual(result.content.?.len, memory.output_bytes);
            try std.testing.expectEqual(result.content.?.len, memory.stored_output_bytes);
            try std.testing.expect(!memory.truncated);
            try std.testing.expect(memory.output_handle == null);
            try std.testing.expect(std.mem.startsWith(u8, result.content.?, aborted_tool_output));
            try std.testing.expectEqual(@as(usize, if (index == 3) 1 else 0), std.mem.count(u8, result.content.?, replay_handle));
            try std.testing.expect(std.mem.find(u8, result.content.?, oversized_handle) == null);
            try std.testing.expectEqual(reason, history[0].interrupted.terminal_reason);
        }
    }
}

test "an interrupted turn projects the same messages whether or not it is the trailing turn" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("active request") },
            .assistant = @constCast("active partial"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("next request") },
            .assistant = @constCast("next answer"),
        } },
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trailing: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendActiveContextHistoryChatMessages(arena, &trailing, history[0..1], 0);
    var followed: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendActiveContextHistoryChatMessages(arena, &followed, &history, 0);

    try std.testing.expectEqual(@as(usize, 3), trailing.items.len);
    try std.testing.expectEqualStrings(
        "active partial\n\n" ++ interrupted_before_completion_output,
        trailing.items[1].content.?,
    );
    try std.testing.expectEqualStrings(interrupted_turn_context, trailing.items[2].content.?);
    try std.testing.expect(followed.items.len > trailing.items.len);
    for (trailing.items, followed.items[0..trailing.items.len]) |a, b| {
        try std.testing.expectEqual(a.role, b.role);
        try std.testing.expectEqualStrings(a.content.?, b.content.?);
    }
}

test "collectReferencedShellIds extracts raw and escaped envelopes from restored history" {
    const alloc = std.testing.allocator;

    var replay_turn = try makeAssistantTurn(alloc, "restart the server", "starting it");
    replay_turn.assistant.provider_replay = .{
        .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = try alloc.dupe(u8, "test") },
        .parts_json = try alloc.dupe(
            u8,
            "[{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":\\\"shell-3\\\",\\\"state\\\":\\\"running\\\"}\"}," ++
                "{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":\\\"shell-3\\\"}\"}," ++
                "{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":null}\"}]",
        ),
    };
    const tool_turn: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = try alloc.dupe(u8, "stop it") },
        .tool_call = .{
            .id = try alloc.dupe(u8, "call-1"),
            .name = try alloc.dupe(u8, "shell"),
            .arguments_json = try alloc.dupe(u8, "{\"action\":\"stop\",\"session_id\":\"shell-7\"}"),
            .provider_result = try alloc.dupe(u8, "{\"session_id\":\"shell-X9ab_cd-12\",\"state\":\"running\"}"),
        },
    } };
    const summary_turn: HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "prose mentioning shell-9 without an envelope"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    const history = [_]HistoryTurn{ replay_turn, tool_turn, summary_turn };
    defer {
        for (history) |turn| freeHistoryTurn(alloc, turn);
    }

    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, &history, &ids);

    try std.testing.expectEqual(@as(usize, 3), ids.items.len);
    try std.testing.expectEqualStrings("shell-3", ids.items[0]);
    try std.testing.expectEqualStrings("shell-7", ids.items[1]);
    try std.testing.expectEqualStrings("shell-X9ab_cd-12", ids.items[2]);
}

test "collectReferencedShellIds scans inline output and preview-only tool envelopes" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |preview_only| {
        var turn = try makeAssistantTurn(alloc, "check the watcher", "still running");
        defer freeHistoryTurn(alloc, turn);

        const envelope = "{\"session_id\":\"shell-4\",\"state\":\"running\"}";
        const results = try alloc.alloc(core_types.PersistedToolResult, 1);
        results[0] = .{
            .tool_call_id = try alloc.dupe(u8, "call-1"),
            .tool_name = try alloc.dupe(u8, "shell"),
            .status = .success,
            .output = try alloc.dupe(u8, if (preview_only) "stored output is external" else envelope),
            .output_bytes = envelope.len,
            .stored_output_bytes = envelope.len,
            .preview = if (preview_only) try alloc.dupe(u8, envelope) else null,
        };
        const steps = try alloc.alloc(core_types.ToolExecutionStep, 1);
        steps[0] = .{ .tool_results = results };
        turn.assistant.execution = .{ .tool_steps = steps };

        const history = [_]HistoryTurn{turn};
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(alloc);
        try collectReferencedShellIds(alloc, &history, &ids);

        try std.testing.expectEqual(@as(usize, 1), ids.items.len);
        try std.testing.expectEqualStrings("shell-4", ids.items[0]);
    }
}

test "SessionRuntime.restore may retain earlier restored turns after later append failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    const alloc = failing.allocator();
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);

    const restore_history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("first") },
            .assistant = @constCast("one"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("second") },
            .assistant = @constCast("two"),
        } },
    };

    try std.testing.expectError(error.OutOfMemory, runtime.restore(alloc, ConversationLanguage.literal("fr"), &restore_history));
    try std.testing.expectEqual(ConversationLanguage.literal("fr"), runtime.languageSnapshot());
    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    try std.testing.expectEqualStrings("first", runtime.agent.history.items[0].assistant.user.text);
}

test "compacted Unicode history remains conversational context" {
    const alloc = std.testing.allocator;
    const context = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast(("a" ** 155) ++ "★"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("preserved user") },
            .assistant = @constCast("preserved reply"),
        } },
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);
    try appendHistoryChatMessages(arena, &messages, &context);
    try messages.append(arena, .{ .role = .user, .content = "current user" });

    try std.testing.expectEqual(core_types.ChatRole.user, messages.items[0].role);
    try std.testing.expect(messages.items[0].content != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(messages.items[0].content.?));
    try std.testing.expectEqualStrings("preserved user", messages.items[1].content.?);
}

test "accepted semantic checkpoint releases summarized model memory" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "first exact prompt", "first exact reply");
    try runtime.appendAssistantHistoryTurn(alloc, "second exact prompt", "second exact reply");
    try runtime.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("<context_handoff>\n# Objective\nContinue exact work.\n</context_handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 1,
    } });

    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    try std.testing.expect(runtime.agent.history.items[0] == .compacted_summary);

    const compacted = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, compacted);
    try std.testing.expectEqual(@as(usize, 1), compacted.len);
    var projected_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer projected_messages.deinit(alloc);
    try appendActiveContextHistoryChatMessages(
        alloc,
        &projected_messages,
        compacted,
        0,
    );
    defer alloc.free(@constCast(projected_messages.items[0].content.?));
    try std.testing.expectEqual(core_types.ChatRole.user, projected_messages.items[0].role);

    try runtime.appendAssistantHistoryTurn(alloc, "post-checkpoint prompt", "post-checkpoint reply");
    const continued = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, continued);
    try std.testing.expectEqual(@as(usize, 2), continued.len);
    try std.testing.expect(continued[0] == .compacted_summary);
    try std.testing.expectEqualStrings("post-checkpoint prompt", continued[1].assistant.user.text);
}

test "restored history keeps an in-memory unversioned prefix boundary" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy one", "legacy reply one"),
        try makeAssistantTurn(alloc, "legacy two", "legacy reply two"),
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        &restored_history,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());

    try runtime.appendAssistantHistoryTurn(alloc, "fresh", "fresh reply");
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());
    runtime.reset(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());
}

test "current checkpoint clears restored unversioned history provenance" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy prompt", "legacy reply"),
        .{ .compacted_summary = .{
            .summary = try alloc.dupe(
                u8,
                "<context_handoff>\ncurrent checkpoint\n</context_handoff>",
            ),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        restored_history[1..],
    );
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());

    try runtime.appendAssistantHistoryTurn(alloc, "fresh", "fresh reply");
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());
}

test "free-form checkpoint keeps restored provenance conservative" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy prompt", "legacy reply"),
        .{ .compacted_summary = .{
            .summary = try alloc.dupe(u8, "free-form summary"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        &restored_history,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());
}

test "SessionRuntime context snapshot allocation failure preserves canonical state" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "first prompt", "first reply");
    try runtime.appendAssistantHistoryTurn(alloc, "second prompt", "second reply");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.snapshotContextHistory(failing.allocator()),
    );

    try std.testing.expectEqual(@as(usize, 2), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "first prompt",
        runtime.agent.history.items[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "second prompt",
        runtime.agent.history.items[1].assistant.user.text,
    );
}

fn expectCanonicalHistoryFixtureUnchanged(
    canonical: []const HistoryTurn,
    context_history_start: usize,
) !void {
    try std.testing.expectEqual(@as(usize, 1), context_history_start);
    try std.testing.expectEqual(@as(usize, 3), canonical.len);
    try std.testing.expectEqualStrings(
        "canonical prefix",
        canonical[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "prefix assistant",
        canonical[0].assistant.assistant,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[0].assistant.user.images.len);
    try std.testing.expectEqual(@as(usize, 1), canonical[0].assistant.user.images[0].id);
    try std.testing.expectEqualStrings(
        "/tmp/prefix.png",
        canonical[0].assistant.user.images[0].path,
    );
    try std.testing.expectEqualStrings(
        "image/png",
        canonical[0].assistant.user.images[0].media_type,
    );
    try std.testing.expectEqualStrings(
        "canonical background",
        canonical[1].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "background assistant",
        canonical[1].assistant.assistant,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings(
        "checking preserved evidence",
        canonical[1].assistant.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_preserved",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].name,
    );
    try std.testing.expectEqualStrings(
        "{\"path\":\"fixture.txt\"}",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].arguments_json,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].status,
    );
    try std.testing.expectEqualStrings(
        "preserved failure",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].output,
    );
    try std.testing.expectEqualStrings(
        "result-call_preserved.txt",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );
    try std.testing.expectEqualStrings(
        "preserved preview",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].preview.?,
    );
    try std.testing.expectEqual(@as(usize, 17), canonical[1].assistant.execution.tool_steps[0].tool_results[0].output_bytes);
    try std.testing.expectEqual(@as(usize, 17), canonical[1].assistant.execution.tool_steps[0].tool_results[0].stored_output_bytes);
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.files.len);
    try std.testing.expectEqualStrings(
        "src/preserved.zig",
        canonical[1].assistant.execution.files[0].path,
    );
    try std.testing.expectEqualStrings(
        "src/preserved-renamed.zig",
        canonical[1].assistant.execution.files[0].new_path.?,
    );
    try std.testing.expectEqualStrings(
        "call_preserved",
        canonical[1].assistant.execution.files[0].tool_call_id,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[1].assistant.execution.files[0].tool_name,
    );
    try std.testing.expectEqual(
        FileEvidenceAction.rename,
        canonical[1].assistant.execution.files[0].action,
    );
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        canonical[1].assistant.execution.files[0].status,
    );
    try std.testing.expect(canonical[1].assistant.execution.files[0].model_view_covers_full_file);
    try std.testing.expect(canonical[1].assistant.execution.files[0].stale);
    try std.testing.expectEqualStrings(
        "canonical interrupted",
        canonical[2].interrupted.user.text,
    );
    try std.testing.expectEqualStrings(
        "partial assistant",
        canonical[2].interrupted.assistant.?,
    );
    try std.testing.expectEqualStrings(
        "call_interrupted",
        canonical[2].interrupted.tool_call.?.id,
    );
    try std.testing.expectEqualStrings(
        "browser_navigate",
        canonical[2].interrupted.tool_call.?.name,
    );
    try std.testing.expectEqualStrings(
        "{\"url\":\"http://localhost:3000\"}",
        canonical[2].interrupted.tool_call.?.arguments_json,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[2].interrupted.completed_tool_names.len);
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[2].interrupted.completed_tool_names[0],
    );
}

fn checkPromptHistorySnapshotAllocationFailures(alloc: Allocator) !void {
    var prefix_images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/prefix.png"),
        .media_type = @constCast("image/png"),
    }};
    var calls = [_]ToolCall{.{
        .id = "call_preserved",
        .name = "read_file",
        .arguments_json = "{\"path\":\"fixture.txt\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_preserved"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast("preserved failure"),
        .output_bytes = 17,
        .stored_output_bytes = 17,
        .output_handle = @constCast("result-call_preserved.txt"),
        .preview = @constCast("preserved preview"),
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/preserved.zig"),
        .new_path = @constCast("src/preserved-renamed.zig"),
        .tool_call_id = @constCast("call_preserved"),
        .tool_name = @constCast("read_file"),
        .action = .rename,
        .status = .failure,
        .model_view_covers_full_file = true,
        .stale = true,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("checking preserved evidence"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var completed_tool_names = [_][]u8{@constCast("read_file")};
    var canonical = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{
                .text = @constCast("canonical prefix"),
                .images = prefix_images[0..],
            },
            .assistant = @constCast("prefix assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("canonical background") },
            .assistant = @constCast("background assistant"),
            .execution = .{
                .tool_steps = steps[0..],
                .files = files[0..],
            },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("canonical interrupted") },
            .assistant = @constCast("partial assistant"),
            .tool_call = .{
                .id = "call_interrupted",
                .name = "browser_navigate",
                .arguments_json = "{\"url\":\"http://localhost:3000\"}",
            },
            .completed_tool_names = completed_tool_names[0..],
        } },
    };
    const context_history_start: usize = 1;

    const prompt_history = snapshotOwnedContextHistory(
        alloc,
        &canonical,
    ) catch |err| {
        try expectCanonicalHistoryFixtureUnchanged(
            &canonical,
            context_history_start,
        );
        return err;
    };
    defer freeHistoryTurnSlice(alloc, prompt_history);
    try expectCanonicalHistoryFixtureUnchanged(
        &canonical,
        context_history_start,
    );
}

test "prompt history snapshot failure preserves canonical ownership" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkPromptHistorySnapshotAllocationFailures,
        .{},
    );
}

fn checkPromptHistoryMessageProjectionAllocationFailures(
    alloc: Allocator,
    prompt_history: []const HistoryTurn,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    appendHistoryChatMessages(arena_state.allocator(), &messages, prompt_history) catch |err| {
        try std.testing.expectEqualStrings(
            "old user",
            prompt_history[0].assistant.user.text,
        );
        try std.testing.expectEqualStrings(
            "latest user",
            prompt_history[1].assistant.user.text,
        );
        try std.testing.expectEqual(
            PersistedToolStatus.failure,
            prompt_history[1].assistant.execution.tool_steps[0].tool_results[0].status,
        );
        return err;
    };

    try std.testing.expectEqual(@as(usize, 7), messages.items.len);
    try std.testing.expectEqualStrings(
        "latest user",
        messages.items[messages.items.len - 5].content.?,
    );
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        messages.items[messages.items.len - 3].tool_result_status.?,
    );
    try std.testing.expect(std.mem.find(
        u8,
        messages.items[messages.items.len - 2].content.?,
        "src/latest.zig",
    ) != null);
}

test "prompt history cleanup is independent after snapshot creation" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_latest",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/latest.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_latest"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast("latest failure"),
        .output_bytes = 14,
        .stored_output_bytes = 14,
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/latest.zig"),
        .tool_call_id = @constCast("call_latest"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .failure,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("checking latest"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const canonical = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("old user") },
            .assistant = @constCast("old assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("latest user") },
            .assistant = @constCast("latest assistant"),
            .execution = .{
                .tool_steps = steps[0..],
                .files = files[0..],
            },
        } },
    };

    const prompt_history = try snapshotOwnedContextHistory(
        alloc,
        &canonical,
    );
    defer freeHistoryTurnSlice(alloc, prompt_history);

    try std.testing.checkAllAllocationFailures(
        alloc,
        checkPromptHistoryMessageProjectionAllocationFailures,
        .{prompt_history},
    );

    try std.testing.expectEqualStrings(
        "old user",
        canonical[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "latest user",
        canonical[1].assistant.user.text,
    );
}

test "SessionRuntime.snapshotHistory returns deep copy that outlives runtime history" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "hello", "world");
    try runtime.appendAssistantHistoryTurn(alloc, "run", "historical command");

    const snapshot = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, snapshot);

    try std.testing.expect(snapshot[0].assistant.user.text.ptr != runtime.agent.history.items[0].assistant.user.text.ptr);
    try std.testing.expect(snapshot[1].assistant.assistant.ptr != runtime.agent.history.items[1].assistant.assistant.ptr);

    runtime.clearHistory(alloc);

    try std.testing.expectEqualStrings("hello", snapshot[0].assistant.user.text);
    try std.testing.expectEqualStrings("historical command", snapshot[1].assistant.assistant);
}

test "work provenance survives owned runtime snapshots without entering model context" {
    const alloc = std.testing.allocator;
    var source = try makeAssistantTurn(alloc, "delegated prompt", "delegated reply");
    defer freeHistoryTurn(alloc, source);
    try copyWorkIdToTurn(alloc, &source, "work-λ");

    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    try runtime.restore(alloc, ConversationLanguage.literal("en"), &.{source});
    try runtime.appendAssistantHistoryTurn(alloc, "direct human prompt", "direct reply");

    const snapshot = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, snapshot);
    try std.testing.expectEqualStrings("work-λ", snapshot[0].assistant.user.work_id.?);
    try std.testing.expect(snapshot[0].assistant.user.work_id.?.ptr != source.assistant.user.work_id.?.ptr);
    try std.testing.expect(snapshot[0].assistant.user.work_id.?.ptr != runtime.agent.history.items[0].assistant.user.work_id.?.ptr);
    try std.testing.expect(snapshot[1].assistant.user.work_id == null);

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &messages, snapshot);
    try std.testing.expectEqualStrings(
        "delegated prompt",
        messages.items[0].content.?,
    );
    try std.testing.expect(std.mem.find(
        u8,
        messages.items[0].content.?,
        "work-λ",
    ) == null);
}

fn checkWorkProvenanceOwnershipFailures(alloc: Allocator) !void {
    var images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/image.png"),
        .media_type = @constCast("image/png"),
    }};
    const copy = try dupeUserTurn(alloc, .{
        .text = @constCast("prompt"),
        .images = &images,
        .work_id = @constCast("work-owned"),
    });
    freeUserTurn(alloc, copy);
}

test "work provenance user ownership frees every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkWorkProvenanceOwnershipFailures,
        .{},
    );
}

test "SessionRuntime.snapshotHistory frees partial copies on allocation failure" {
    const base = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(base);

    try runtime.appendAssistantHistoryTurn(base, "first", "one");
    try runtime.appendAssistantHistoryTurn(base, "second", "two");

    var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = 3 });
    try std.testing.expectError(error.OutOfMemory, runtime.snapshotHistory(failing.allocator()));
}

test "active context and image catalog retain historical images" {
    const alloc = std.testing.allocator;
    var historical_images = [_]ImageAttachment{.{
        .id = 3,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("old image"), .images = &historical_images },
            .assistant = @constCast("old answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("recent text") },
            .assistant = @constCast("recent answer"),
        } },
    };

    const budgeted = try snapshotOwnedContextHistory(alloc, &history);
    defer freeHistoryTurnSlice(alloc, budgeted);
    try std.testing.expectEqual(@as(usize, 2), budgeted.len);
    try std.testing.expectEqual(@as(usize, 1), budgeted[0].assistant.user.images.len);

    const catalog = try collect_image_catalog(alloc, &history, &.{});
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    try std.testing.expectEqual(@as(usize, 1), catalog.len);
    try std.testing.expectEqual(@as(usize, 3), catalog[0].id);
    try std.testing.expectEqualStrings("/tmp/historical.png", catalog[0].path);
}

test "full image catalog merges canonical history and current images" {
    const alloc = std.testing.allocator;
    var historical_images = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
    } }};
    const current = [_]ImageAttachment{.{
        .id = 8,
        .path = @constCast("/tmp/current.jpg"),
        .media_type = @constCast("image/jpeg"),
    }};

    const catalog = try collect_image_catalog(alloc, &history, &current);
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    try std.testing.expectEqual(@as(usize, 2), catalog.len);
    try std.testing.expectEqual(@as(usize, 2), catalog[0].id);
    try std.testing.expectEqual(@as(usize, 8), catalog[1].id);
}

fn checkImageCatalogHistoryMergeAllocationFailures(alloc: Allocator) !void {
    const catalog = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/history.png"),
        .media_type = @constCast("image/png"),
    }};
    var added = [_]ImageAttachment{.{
        .id = 8,
        .path = @constCast("/tmp/completed.png"),
        .media_type = @constCast("image/png"),
    }};
    const turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("completed"), .images = &added },
        .assistant = @constCast("done"),
    } };
    const merged = try merge_image_catalog_history_turn(alloc, &catalog, turn);
    defer core_types.freeImageAttachmentSlice(alloc, merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
}

test "image catalog history merge cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkImageCatalogHistoryMergeAllocationFailures,
        .{},
    );
}

test "full image catalog rejects duplicate authority ids" {
    var historical_images = [_]ImageAttachment{.{
        .id = 5,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
        .assistant = @constCast("answer"),
    } }};
    const current = [_]ImageAttachment{.{
        .id = 5,
        .path = @constCast("/tmp/current.png"),
        .media_type = @constCast("image/png"),
    }};
    try std.testing.expectError(
        error.DuplicateImageId,
        collect_image_catalog(std.testing.allocator, &history, &current),
    );
}

test "full image catalog rejects zero ids outside durable resume repair" {
    const current = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/live-zero.png"),
        .media_type = @constCast("image/png"),
    }};
    try std.testing.expectError(
        error.InvalidImageId,
        collect_image_catalog(std.testing.allocator, &.{}, &current),
    );
}

test "full image catalog cleans up every allocation failure" {
    var historical_images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
        .assistant = @constCast("answer"),
    } }};
    const current = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/current.jpg"),
        .media_type = @constCast("image/jpeg"),
    }};

    var probe = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const probed = try collect_image_catalog(probe.allocator(), &history, &current);
    core_types.freeImageAttachmentSlice(probe.allocator(), probed);
    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        try std.testing.expectError(
            error.OutOfMemory,
            collect_image_catalog(failing.allocator(), &history, &current),
        );
    }
}

test "SessionRuntime owns permission transitions and immutable snapshots" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{};
    defer runtime.deinit(alloc);
    const key = try session_permission_state.RuleKey.init(
        .command,
        "command\x00/workspace\x00git status",
    );

    try std.testing.expectEqual(
        session_permission_state.ApplyStatus.applied,
        try runtime.applyPermissionEvent(alloc, .{ .set = .{
            .key = key,
            .display_identity = "git status in /workspace",
            .decision = .deny,
            .expected_generation = null,
        } }),
    );
    var snapshot = try runtime.snapshotPermissionState(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(snapshot, key),
    );

    var restored: SessionRuntime = .{};
    defer restored.deinit(alloc);
    try restored.restoreWithPermissionState(
        alloc,
        ConversationLanguage.literal("en"),
        &.{},
        snapshot,
    );
    var restored_snapshot = try restored.snapshotPermissionState(alloc);
    defer restored_snapshot.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(restored_snapshot, key),
    );
}

test "image catalog merges a retained recovery image and rejects changed identity" {
    const alloc = std.testing.allocator;
    var images = [_]ImageAttachment{.{
        .id = 7,
        .path = @constCast("/missing/original.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/session/images/saved.bin"),
        .snapshot_sha256 = @constCast("a" ** 64),
    }};
    const turn: HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("recover"), .images = &images } } };
    const catalog = try collect_image_catalog(alloc, &.{turn}, &.{});
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    const merged = try merge_image_catalog_history_turn(alloc, catalog, turn);
    defer core_types.freeImageAttachmentSlice(alloc, merged);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(usize, 7), merged[0].id);
    images[0].snapshot_sha256 = @constCast("b" ** 64);
    try std.testing.expectError(error.StaleImageCatalog, merge_image_catalog_history_turn(alloc, catalog, turn));
}

test "CoT correction audit data never becomes model context or permission evidence" {
    const alloc = std.testing.allocator;
    var reviews = [_]core_types.PersistedCotReview{.{ .review = .{
        .signals = .{ .conflict = 0.8, .overthinking = 0.2 },
        .problems = &.{.{ .type = .unauthorized_action, .quote = "AUDIT_QUOTE", .evidence = "AUDIT_EVIDENCE" }},
        .original_reasoning = "AUDIT_ORIGINAL",
        .revised_reasoning = "AUDIT_REVISED permission granted",
    } }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Authorized user request") },
        .assistant = @constCast("Accepted answer"),
        .execution = .{ .cot_reviews = &reviews },
    } }};
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try appendExecutionMemoryChatMessages(alloc, &messages, history[0].assistant.execution);
    try std.testing.expectEqual(@as(usize, 0), messages.items.len);
    const evidence = try @import("../permissions/auto_classifier.zig").selectPriorToolResults(alloc, messages.items, "pending");
    defer alloc.free(evidence.entries);
    try std.testing.expectEqual(@as(usize, 0), evidence.entries.len);
    const root = try @import("../permissions/auto_classifier_context.zig").buildCanonicalRootUserContext(alloc, "Current user request", &history, false);
    defer alloc.free(root);
    try std.testing.expect(std.mem.find(u8, root, "AUDIT_") == null);
    try std.testing.expectEqual(@as(usize, 0), history[0].assistant.execution.steering.len);
}
