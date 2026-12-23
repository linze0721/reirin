const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const result_store = @import("result_store.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_usage = @import("session_usage.zig");
const types = @import("../shared/types.zig");
const model_provider = @import("../config/model_provider.zig");
const context_limits = @import("../config/context_limits.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
pub const event_frame_max_bytes: usize = context_limits.emergency_ceiling_bytes;

pub const Identifier = [16]u8;
// Readers accept only this version; writers always emit it.
pub const conversation_schema_version: u8 = 5;
pub const max_conversation_text_bytes: usize = event_frame_max_bytes;
pub const max_conversation_identity_bytes: usize = types.ConversationIdentity.max_bytes;
pub const max_conversation_arguments_bytes: usize = event_frame_max_bytes;
pub const max_conversation_preview_bytes: usize = result_store.preview_bytes;

pub const ArtifactCompleteness = enum {
    complete,
    partial,
    unknown,
};

pub const ConversationText = struct {
    text: []const u8,
    presentation_id: ?[]const u8 = null,
    /// Explicit occurrence provenance; absent legacy batch times are unknown.
    created_at_ms: ?i64 = null,
    delivery: types.SteeringDeliveryForm = .plain,
    /// Present only on host-reminder steering frames; plain steering frames
    /// keep their exact older shape.
    host_reminder: ?types.HostReminderMeta = null,
    root_user_authority: bool = false,
    host_reminder_notice: ?[]const u8 = null,

    pub fn jsonStringify(self: ConversationText, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("text");
        try writer.write(self.text);
        if (self.created_at_ms) |timestamp| {
            try writer.objectField("created_at_ms");
            try writer.write(timestamp);
        }
        if (self.delivery != .plain) {
            try writer.objectField("delivery");
            try writer.write(self.delivery);
        }
        if (self.root_user_authority) {
            try writer.objectField("root_user_authority");
            try writer.write(true);
        }
        if (self.host_reminder) |meta| {
            try writer.objectField("host_reminder");
            try writer.write(meta);
        }
        if (self.host_reminder_notice) |notice| {
            try writer.objectField("host_reminder_notice");
            try writer.write(notice);
        }
        try writer.endObject();
    }
};

pub const ConversationAssistant = struct {
    text: []const u8,
    created_at_ms: ?i64 = null,
    provider_replay: ?types.ProviderReplay = null,
    standalone_response: bool = false,
};

pub const ConversationUser = struct {
    text: []const u8,
    images: []const types.ImageAttachment = &.{},
    /// Branch-only metadata. ConversationWriter moves these into
    /// session_user_meta.zig sidecars before encoding, so new frames keep the
    /// shape older strict readers parse. Inline values from earlier branch
    /// builds still decode and re-encode unchanged (tree projection, forks).
    skills: []const []const u8 = &.{},
    presentation_id: ?[]const u8 = null,
    root_turn_id: ?u64 = null,
    /// Promoted live steering; absent on historical ordinary turns.
    continuation: bool = false,
    /// Typed host purpose; omitted when false for legacy user frame stability.
    host_continuation: bool = false,
    work_id: ?[]const u8 = null,
    /// Host-authored runtime context stamped onto this user turn. Omitted from
    /// the frame when null so unstamped user frames keep their exact bytes.
    runtime_context: ?[]const u8 = null,
    /// Typed original and applied edits for a corrected prompt; `text` is the
    /// corrected text. Omitted when null so uncorrected frames keep their
    /// exact bytes.
    correction: ?types.PromptCorrection = null,

    pub fn jsonStringify(self: ConversationUser, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("text");
        try writer.write(self.text);
        try writer.objectField("images");
        try writer.write(self.images);
        if (self.skills.len != 0) {
            try writer.objectField("skills");
            try writer.write(self.skills);
        }
        if (self.presentation_id) |id| {
            try writer.objectField("presentation_id");
            try writer.write(id);
        }
        if (self.root_turn_id) |id| {
            try writer.objectField("root_turn_id");
            try writer.write(id);
        }
        if (self.continuation) {
            try writer.objectField("continuation");
            try writer.write(true);
        }
        if (self.host_continuation) {
            try writer.objectField("host_continuation");
            try writer.write(true);
        }
        try writer.objectField("work_id");
        try writer.write(self.work_id);
        if (self.runtime_context) |context| {
            try writer.objectField("runtime_context");
            try writer.write(context);
        }
        if (self.correction) |correction| {
            try writer.objectField("correction");
            try writer.write(correction);
        }
        try writer.endObject();
    }
};

pub const ConversationToolCall = struct {
    created_at_ms: ?i64 = null,
    code_origin: ?types.CodeCallOrigin = null,
    call_id: []const u8,
    tool_name: []const u8,
    arguments_json: []const u8,
    argument_integrity: types.ToolArgumentIntegrity = .valid,
    provisional_id: ?[]const u8 = null,
    provider_result: ?[]const u8 = null,
    native: ?types.NativeToolCall = null,
    final_identity: types.FinalToolIdentity = .valid,
    provenance: types.ToolExecutionProvenance = .reirin_local,

    pub fn jsonStringify(self: ConversationToolCall, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (std.meta.fields(ConversationToolCall)) |field| {
            if (!std.mem.eql(u8, field.name, "native") or self.native != null) {
                try writer.objectField(field.name);
                try writer.write(@field(self, field.name));
            }
        }
        try writer.endObject();
    }
};

pub const ConversationToolResult = struct {
    call_id: []const u8,
    tool_name: []const u8,
    status: types.PersistedToolStatus,
    artifact_ref: []const u8,
    tool_image_handle: ?[]const u8 = null,
    output_bytes: ?u64 = null,
    stored_bytes: u64,
    completeness: ArtifactCompleteness,
    preview: ?[]const u8 = null,
    provider_native: bool = false,
    review_feedback: bool = false,
    native: ?types.NativeToolResult = null,
    created_at_ms: i64 = 0,
    permission_feedback: []const []const u8 = &.{},
    committed_file_presentation: ?types.CommittedFilePresentation = null,
    command_replay_ref: ?[]const u8 = null,
    command_replay_bytes: ?u64 = null,
    command_process_presentation: ?types.CommandProcessPresentation = null,
    terminal_action_presentation: ?types.TerminalActionPresentation = null,

    pub fn jsonStringify(self: ConversationToolResult, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (std.meta.fields(ConversationToolResult)) |field| {
            if ((!std.mem.eql(u8, field.name, "review_feedback") or self.review_feedback) and
                (!std.mem.eql(u8, field.name, "native") or self.native != null))
            {
                try writer.objectField(field.name);
                try writer.write(@field(self, field.name));
            }
        }
        try writer.endObject();
    }
};

pub const ConversationInterruption = struct {
    reason: session.InterruptedTerminalReason,
    partial_text: ?[]const u8 = null,
    assistant_created_at_ms: ?i64 = null,
    command_replay_ref: ?[]const u8 = null,
    command_replay_bytes: ?u64 = null,
    command_artifact_ref: ?[]const u8 = null,
    files: []const types.FileEvidence = &.{},
    turn_summary: ?types.TurnSummary = null,
    checklist: ?types.TurnChecklist = null,
    cancellation_origin: types.CancellationOrigin = .turn,
    conversation_pins: ?types.ConversationPins = null,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !ConversationInterruption {
        const Wire = struct {
            reason: session.InterruptedTerminalReason,
            partial_text: ?[]const u8 = null,
            assistant_created_at_ms: ?i64 = null,
            command_replay_ref: ?[]const u8 = null,
            command_replay_bytes: ?u64 = null,
            command_artifact_ref: ?[]const u8 = null,
            files: []const types.FileEvidence = &.{},
            turn_summary: ?types.TurnSummary = null,
            checklist: ?types.TurnChecklist = null,
            cancellation_origin: std.json.Value = .{ .string = "turn" },
            conversation_pins: ?types.ConversationPins = null,
        };
        const wire = try std.json.innerParse(Wire, alloc, source, options);
        // The default enum decoder also accepts numeric tags, not just names.
        if (wire.cancellation_origin != .string) return error.UnexpectedToken;
        const origin = std.meta.stringToEnum(types.CancellationOrigin, wire.cancellation_origin.string) orelse
            return error.InvalidEnumTag;
        return .{
            .reason = wire.reason,
            .partial_text = wire.partial_text,
            .assistant_created_at_ms = wire.assistant_created_at_ms,
            .command_replay_ref = wire.command_replay_ref,
            .command_replay_bytes = wire.command_replay_bytes,
            .command_artifact_ref = wire.command_artifact_ref,
            .files = wire.files,
            .turn_summary = wire.turn_summary,
            .checklist = wire.checklist,
            .cancellation_origin = origin,
            .conversation_pins = wire.conversation_pins,
        };
    }

    // Keep ordinary record bytes unchanged. Older strict readers reject the
    // optional compaction origin; they cannot safely replay those records.
    pub fn jsonStringify(self: ConversationInterruption, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("reason");
        try writer.write(self.reason);
        try writer.objectField("partial_text");
        try writer.write(self.partial_text);
        if (self.assistant_created_at_ms) |timestamp| {
            try writer.objectField("assistant_created_at_ms");
            try writer.write(timestamp);
        }
        try writer.objectField("command_replay_ref");
        try writer.write(self.command_replay_ref);
        try writer.objectField("command_replay_bytes");
        try writer.write(self.command_replay_bytes);
        try writer.objectField("command_artifact_ref");
        try writer.write(self.command_artifact_ref);
        try writer.objectField("files");
        try writer.write(self.files);
        try writer.objectField("turn_summary");
        try writer.write(self.turn_summary);
        // Omitted when absent so records without a checklist keep their bytes.
        if (self.checklist) |checklist| {
            try writer.objectField("checklist");
            try writer.write(checklist);
        }
        if (self.cancellation_origin == .compaction) {
            try writer.objectField("cancellation_origin");
            try writer.write(self.cancellation_origin);
        }
        if (self.conversation_pins) |pins| {
            try writer.objectField("conversation_pins");
            try writer.write(pins);
        }
        try writer.endObject();
    }
};

pub const ConversationTurnCompleted = struct {
    files: []const types.FileEvidence = &.{},
    turn_summary: ?types.TurnSummary = null,
    provider_error: ?@import("../i18n/localized_text.zig").LocalizedText = null,
    checklist: ?types.TurnChecklist = null,
    conversation_pins: ?types.ConversationPins = null,

    pub fn jsonStringify(self: ConversationTurnCompleted, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("files");
        try writer.write(self.files);
        try writer.objectField("turn_summary");
        try writer.write(self.turn_summary);
        if (self.provider_error) |message| {
            try writer.objectField("provider_error");
            try writer.write(message);
        }
        if (self.checklist) |checklist| {
            try writer.objectField("checklist");
            try writer.write(checklist);
        }
        if (self.conversation_pins) |pins| {
            try writer.objectField("conversation_pins");
            try writer.write(pins);
        }
        try writer.endObject();
    }
};

pub const ConversationCheckpoint = struct {
    covers_through_seq: u64,
    summary: []const u8,
    /// Snapcompact archive pages as session image locators plus digest; never
    /// inline bytes. Omitted from the frame when empty.
    frames: []const types.ImageAttachment = &.{},
    snapcompact_archive: ?types.SnapcompactArchive = null,

    pub fn jsonStringify(self: ConversationCheckpoint, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("covers_through_seq");
        try writer.write(self.covers_through_seq);
        try writer.objectField("summary");
        try writer.write(self.summary);
        if (self.frames.len > 0) {
            try writer.objectField("frames");
            try writer.write(self.frames);
        }
        if (self.snapcompact_archive) |archive| {
            try writer.objectField("snapcompact_archive");
            try writer.write(archive);
        }
        try writer.endObject();
    }
};

pub const ConversationCotReview = struct {
    signals: types.CotReviewSignals,
    problems: []const types.CotReviewProblem,
    original_reasoning: []const u8,
    revised_reasoning: []const u8,
    created_at_ms: ?i64 = null,

    pub fn review(self: ConversationCotReview) types.CotReview {
        return .{ .signals = self.signals, .problems = self.problems, .original_reasoning = self.original_reasoning, .revised_reasoning = self.revised_reasoning };
    }
};

pub const ConversationEvent = union(enum) {
    user: ConversationUser,
    assistant: ConversationAssistant,
    tool_call: ConversationToolCall,
    tool_result: ConversationToolResult,
    steering: ConversationText,
    cot_review: ConversationCotReview,
    turn_completed: ConversationTurnCompleted,
    interrupted: ConversationInterruption,
    context_checkpoint: ConversationCheckpoint,
};

/// Only independently captured occurrence times may replace batch commit time.
pub fn conversationEventTimestamp(event: ConversationEvent) ?i64 {
    return switch (event) {
        .assistant => |value| value.created_at_ms,
        .steering => |value| value.created_at_ms,
        .cot_review => |value| value.created_at_ms,
        .tool_result => |value| if (value.created_at_ms > 0) value.created_at_ms else null,
        .tool_call => |value| value.created_at_ms,
        else => null,
    };
}

pub const ConversationEnvelope = struct {
    schema_version: u8 = conversation_schema_version,
    seq: u64,
    timestamp_ms: i64,
    event: ConversationEvent,
};

pub const DecodedConversationFrame = std.json.Parsed(ConversationEnvelope);

pub const PendingToolCall = struct {
    call_id: []const u8,
    tool_name: []const u8,
    seq: u64,
};

pub const ConversationStateView = struct {
    last_seq: u64 = 0,
    latest_checkpoint_coverage: u64 = 0,
    pending_tool_calls: []const PendingToolCall = &.{},
    /// When supplied, borrows the owner's call-id to slice-position index.
    pending_tool_call_index: ?*const std.StringHashMapUnmanaged(usize) = null,

    fn pending(self: ConversationStateView, call_id: []const u8) ?PendingToolCall {
        if (self.pending_tool_call_index) |index| {
            return self.pending_tool_calls[index.get(call_id) orelse return null];
        }
        for (self.pending_tool_calls) |call| {
            if (std.mem.eql(u8, call.call_id, call_id)) return call;
        }
        return null;
    }
};

pub const ConversationTransitionError = error{
    UnsupportedConversationSchema,
    OutOfOrderConversationEvent,
    InvalidConversationEvent,
    DuplicateToolCall,
    OrphanToolResult,
    ToolIdentityMismatch,
    InvalidCheckpointCoverage,
    UnresolvedToolCall,
};

pub fn validateConversationTransition(
    state: ConversationStateView,
    envelope: ConversationEnvelope,
) ConversationTransitionError!void {
    if (envelope.schema_version != conversation_schema_version) {
        return error.UnsupportedConversationSchema;
    }
    const expected_seq = std.math.add(u64, state.last_seq, 1) catch
        return error.OutOfOrderConversationEvent;
    if (envelope.seq != expected_seq) return error.OutOfOrderConversationEvent;
    if (envelope.timestamp_ms < 0) return rejectInvalidConversationEvent("envelope-timestamp");
    try validateConversationEventShape(envelope.event);

    switch (envelope.event) {
        .tool_call => |call| {
            if (state.pending(call.call_id) != null) return error.DuplicateToolCall;
        },
        .tool_result => |result| {
            const pending = state.pending(result.call_id) orelse
                return error.OrphanToolResult;
            if (!std.mem.eql(u8, pending.tool_name, result.tool_name)) {
                return error.ToolIdentityMismatch;
            }
        },
        .context_checkpoint => |checkpoint| {
            if (checkpoint.covers_through_seq < state.latest_checkpoint_coverage or
                checkpoint.covers_through_seq > state.last_seq)
            {
                return error.InvalidCheckpointCoverage;
            }
            for (state.pending_tool_calls) |pending| {
                if (pending.seq <= checkpoint.covers_through_seq) {
                    return error.UnresolvedToolCall;
                }
            }
        },
        .turn_completed => if (state.pending_tool_calls.len != 0) {
            return error.UnresolvedToolCall;
        },
        .user, .assistant, .steering, .cot_review, .interrupted => {},
    }
}

/// Validation rejects with the same bare error at every site, which leaves
/// persistence failures undiagnosable. Name the rule so the trace log (and
/// /trace reports) identify the exact rejected invariant without content.
fn rejectInvalidConversationEvent(comptime rule: []const u8) ConversationTransitionError {
    telemetry.log(.err, "session", .{}, "conversation event rejected rule={s}", .{rule});
    return error.InvalidConversationEvent;
}

fn validateConversationEventShape(event: ConversationEvent) ConversationTransitionError!void {
    switch (event) {
        .user => |value| {
            try validateConversationText(value.text);
            for (value.skills) |name| {
                if (@import("../skills/skill_contract.zig").invalidSkillNameCause(name) != null) return rejectInvalidConversationEvent("user-skill-name");
            }
            if (value.presentation_id) |id| try validateConversationIdentity(id);
            if (value.root_turn_id == 0) return rejectInvalidConversationEvent("user-root-turn-id");
            if (value.images.len > 128) return rejectInvalidConversationEvent("user-images-count");
            for (value.images) |image| {
                if (image.path.len == 0 or
                    image.path.len > std.Io.Dir.max_path_bytes or
                    image.media_type.len == 0 or
                    image.media_type.len > max_conversation_identity_bytes or
                    !std.unicode.utf8ValidateSlice(image.path) or
                    !std.unicode.utf8ValidateSlice(image.media_type))
                {
                    return rejectInvalidConversationEvent("user-image-field");
                }
            }
            if (value.work_id) |work_id| try validateConversationIdentity(work_id);
            if (value.runtime_context) |context| try validateConversationText(context);
            if (value.correction) |correction| {
                try validateConversationText(correction.original);
                if (correction.edits.len > types.PromptCorrection.max_edits) return rejectInvalidConversationEvent("user-correction-edits-count");
                for (correction.edits) |edit| {
                    try validateOptionalConversationText(edit.from);
                    try validateOptionalConversationText(edit.to);
                }
            }
        },
        .assistant => |value| {
            try validateOptionalConversationText(value.text);
            if (value.created_at_ms) |timestamp| {
                if (timestamp <= 0) return rejectInvalidConversationEvent("assistant-created-at");
            }
            if (value.provider_replay) |replay| {
                try validateConversationIdentity(replay.source.model);
                if (replay.parts_json.len == 0 or replay.parts_json.len > types.ProviderReplay.max_bytes or
                    !std.unicode.utf8ValidateSlice(replay.parts_json)) return rejectInvalidConversationEvent("assistant-replay-parts");
            }
        },
        .steering => |value| {
            try validateConversationText(value.text);
            if (value.presentation_id) |identity| try validateConversationIdentity(identity);
            if (value.host_reminder) |meta| try validateConversationIdentity(meta.id);
            if (value.root_user_authority and value.host_reminder != null) return rejectInvalidConversationEvent("steering-authority-conflict");
            if (value.created_at_ms) |timestamp| {
                if (timestamp <= 0) return rejectInvalidConversationEvent("steering-created-at");
            }
            if (value.host_reminder_notice) |notice| {
                if (value.host_reminder == null) return rejectInvalidConversationEvent("steering-notice-without-reminder");
                try validateConversationText(notice);
            }
        },
        .cot_review => |value| {
            for ([_]f64{ value.signals.conflict, value.signals.overthinking }) |signal| {
                if (!std.math.isFinite(signal) or signal < 0 or signal > 1) return rejectInvalidConversationEvent("cot-review-signal");
            }
            try validateConversationText(value.original_reasoning);
            try validateConversationText(value.revised_reasoning);
            for (value.problems) |problem| {
                try validateConversationText(problem.quote);
                try validateConversationText(problem.evidence);
            }
            if (value.created_at_ms) |timestamp| {
                if (timestamp <= 0) return rejectInvalidConversationEvent("cot-review-created-at");
            }
        },
        .tool_call => |call| {
            if (call.created_at_ms) |timestamp| {
                if (timestamp <= 0) return rejectInvalidConversationEvent("tool-call-created-at");
            }
            if (call.code_origin) |origin| {
                if (origin.action_id == 0 or origin.ordinal == 0 or origin.ordinal > 64 or
                    call.provenance != .reirin_local or call.provider_result != null) return rejectInvalidConversationEvent("code-call-origin");
            }
            try validateConversationIdentity(call.call_id);
            try validateConversationIdentity(call.tool_name);
            if (call.arguments_json.len == 0 or
                call.arguments_json.len > max_conversation_arguments_bytes or
                !std.unicode.utf8ValidateSlice(call.arguments_json))
            {
                return rejectInvalidConversationEvent("tool-call-arguments");
            }
            if (call.provisional_id) |value| try validateConversationIdentity(value);
            if (call.provider_result) |value| {
                if (value.len > max_conversation_arguments_bytes or
                    !std.unicode.utf8ValidateSlice(value))
                {
                    return rejectInvalidConversationEvent("tool-call-provider-result");
                }
            }
            if (call.native) |native| {
                if (native.raw_json.len == 0 or native.raw_json.len > max_conversation_arguments_bytes or
                    !std.unicode.utf8ValidateSlice(native.raw_json)) return rejectInvalidConversationEvent("tool-call-native");
            }
        },
        .tool_result => |result| {
            if (result.review_feedback and (result.status != .failure or result.provider_native)) {
                return rejectInvalidConversationEvent("tool-result-review-feedback");
            }
            try validateConversationIdentity(result.call_id);
            try validateConversationIdentity(result.tool_name);
            if (result.artifact_ref.len == 0 or
                result.artifact_ref.len > max_conversation_identity_bytes or
                !std.unicode.utf8ValidateSlice(result.artifact_ref))
            {
                return rejectInvalidConversationEvent("tool-result-artifact-ref");
            }
            if (result.preview) |preview| {
                if (preview.len > max_conversation_preview_bytes or
                    !std.unicode.utf8ValidateSlice(preview))
                {
                    return rejectInvalidConversationEvent("tool-result-preview");
                }
            }
            if (result.tool_image_handle) |handle| {
                try validateConversationIdentity(handle);
            }
            if (result.created_at_ms < 0) return rejectInvalidConversationEvent("tool-result-created-at");
            for (result.permission_feedback) |feedback| {
                try validateOptionalConversationText(feedback);
            }
            if (result.committed_file_presentation) |presentation| {
                if (!types.committedFilePresentationContentSourceValid(presentation)) {
                    return rejectInvalidConversationEvent("tool-result-file-presentation-source");
                }
                try validateConversationPath(presentation.path);
                for (presentation.lines) |line| {
                    try validateOptionalConversationText(line.text);
                }
                if (presentation.previous_content) |content| {
                    try validateOptionalConversationText(content);
                }
                if (presentation.after_content) |content| {
                    try validateOptionalConversationText(content);
                }
                if (presentation.lifecycle_id) |lifecycle_id| {
                    try validateConversationIdentity(lifecycle_id.call_id);
                }
                if (presentation.content_handle) |handle| {
                    try validateConversationIdentity(handle);
                }
            }
            if ((result.command_replay_ref == null) !=
                (result.command_replay_bytes == null))
            {
                return rejectInvalidConversationEvent("tool-result-command-replay-pair");
            }
            if (result.command_replay_ref) |handle| {
                try validateConversationIdentity(handle);
            }
            if (result.native) |native| if (native.acknowledged_safety_checks_json) |json| {
                if (json.len > max_conversation_arguments_bytes or !std.unicode.utf8ValidateSlice(json)) {
                    return rejectInvalidConversationEvent("tool-result-native");
                }
            };
        },
        .interrupted => |interrupted| {
            if (interrupted.partial_text) |text| try validateOptionalConversationText(text);
            if (interrupted.assistant_created_at_ms) |timestamp| {
                if (timestamp <= 0) return rejectInvalidConversationEvent("interrupted-assistant-created-at");
            }
            if ((interrupted.command_replay_ref == null) !=
                (interrupted.command_replay_bytes == null))
            {
                return rejectInvalidConversationEvent("interrupted-command-replay-pair");
            }
            if (interrupted.command_replay_ref) |handle| {
                try validateConversationIdentity(handle);
            }
            if (interrupted.command_artifact_ref) |handle| {
                try validateConversationIdentity(handle);
            }
            try validateConversationFiles(interrupted.files);
            if (interrupted.checklist) |checklist| try validateConversationChecklist(checklist);
            if (interrupted.conversation_pins) |pins| {
                pins.validateShape() catch return rejectInvalidConversationEvent("conversation-pins");
            }
        },
        .context_checkpoint => |checkpoint| {
            try validateConversationText(checkpoint.summary);
            if (checkpoint.snapcompact_archive) |archive| {
                try validateOptionalConversationText(archive.source_text);
                try validateOptionalConversationText(archive.initial_request);
                try validateOptionalConversationText(archive.older_summary);
                if (archive.legacy_frames > checkpoint.frames.len) return rejectInvalidConversationEvent("checkpoint-legacy-frames-count");
            }
            for (checkpoint.frames) |frame| {
                const locator = frame.snapshot_path orelse return rejectInvalidConversationEvent("checkpoint-frame-locator");
                const digest = frame.snapshot_sha256 orelse return rejectInvalidConversationEvent("checkpoint-frame-digest");
                if (frame.inline_data != null or
                    frame.id == 0 or
                    digest.len != 64 or
                    !std.mem.startsWith(u8, locator, "images/") or
                    locator.len > std.Io.Dir.max_path_bytes or
                    !std.unicode.utf8ValidateSlice(locator) or
                    frame.path.len == 0 or
                    frame.path.len > std.Io.Dir.max_path_bytes or
                    !std.unicode.utf8ValidateSlice(frame.path) or
                    !std.mem.eql(u8, frame.media_type, "image/png"))
                {
                    return rejectInvalidConversationEvent("checkpoint-frame-field");
                }
            }
        },
        .turn_completed => |completed| {
            try validateConversationFiles(completed.files);
            if (completed.checklist) |checklist| try validateConversationChecklist(checklist);
            if (completed.conversation_pins) |pins| {
                pins.validateShape() catch return rejectInvalidConversationEvent("conversation-pins");
            }
        },
    }
}

/// Mirrors the planner's own text bounds so a saved checklist cannot hold
/// what the planner could not have produced. The step count is unbounded,
/// like the planner's.
fn validateConversationChecklist(checklist: types.TurnChecklist) ConversationTransitionError!void {
    if (checklist.steps.len == 0) return rejectInvalidConversationEvent("checklist-steps-count");
    if (checklist.goal.len > 512 or !std.unicode.utf8ValidateSlice(checklist.goal)) return rejectInvalidConversationEvent("checklist-goal");
    for (checklist.steps) |step| {
        if (step.key.len == 0 or step.key.len > 32 or step.label.len == 0 or step.label.len > 512 or
            !std.unicode.utf8ValidateSlice(step.key) or !std.unicode.utf8ValidateSlice(step.label))
        {
            return rejectInvalidConversationEvent("checklist-step");
        }
        for (step.after) |key| {
            if (key.len == 0 or key.len > 32 or !std.unicode.utf8ValidateSlice(key)) return rejectInvalidConversationEvent("checklist-step");
        }
    }
}

fn validateConversationFiles(files: []const types.FileEvidence) ConversationTransitionError!void {
    for (files) |file| {
        try validateConversationPath(file.path);
        if (file.new_path) |path| try validateConversationPath(path);
        try validateConversationIdentity(file.tool_call_id);
        try validateConversationIdentity(file.tool_name);
    }
}

fn validateConversationPath(path: []const u8) ConversationTransitionError!void {
    if (path.len == 0 or
        path.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(path))
    {
        return rejectInvalidConversationEvent("file-path");
    }
}

fn validateConversationText(text: []const u8) ConversationTransitionError!void {
    if (text.len == 0) return rejectInvalidConversationEvent("text-empty");
    return validateOptionalConversationText(text);
}

fn validateOptionalConversationText(text: []const u8) ConversationTransitionError!void {
    if (text.len > max_conversation_text_bytes or !std.unicode.utf8ValidateSlice(text)) {
        return rejectInvalidConversationEvent("text-field");
    }
}

fn validateConversationIdentity(value: []const u8) ConversationTransitionError!void {
    if (types.ConversationIdentity.invalidReason(value) != null) {
        return rejectInvalidConversationEvent("identity");
    }
}

pub fn encodeConversationFrame(
    alloc: Allocator,
    envelope: ConversationEnvelope,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try appendConversationFrame(&out, envelope);
    return out.toOwnedSlice();
}

/// Appends one frame without allocating an intermediate frame buffer. The
/// caller must discard the writer on failure; its last frame may be partial.
pub fn appendConversationFrame(out: *std.Io.Writer.Allocating, envelope: ConversationEnvelope) !void {
    if (envelope.schema_version != conversation_schema_version or
        envelope.seq == 0 or
        envelope.timestamp_ms < 0)
    {
        return rejectInvalidConversationEvent("envelope-header");
    }
    try validateConversationEventShape(envelope.event);
    const start = out.written().len;
    try std.json.Stringify.value(envelope, .{}, &out.writer);
    try out.writer.writeByte('\n');
    if (out.written().len - start > event_frame_max_bytes) return error.EventFrameTooLarge;
}

/// Test fixture helper: one newline-terminated frame at the current schema.
/// `event_json` is the body of the event object, e.g. `"user":{"text":"x"}`.
pub inline fn testFrame(comptime seq: u64, comptime timestamp_ms: i64, comptime event_json: []const u8) []const u8 {
    return std.fmt.comptimePrint("{{\"schema_version\":{d},\"seq\":{d},\"timestamp_ms\":{d},\"event\":{{{s}}}}}\n", .{ conversation_schema_version, seq, timestamp_ms, event_json });
}

pub fn decodeConversationFrame(
    alloc: Allocator,
    bytes: []const u8,
) !DecodedConversationFrame {
    if (bytes.len == 0 or bytes.len > event_frame_max_bytes or bytes[bytes.len - 1] != '\n') {
        return error.InvalidConversationFrame;
    }
    var parsed = std.json.parseFromSlice(ConversationEnvelope, alloc, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = event_frame_max_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConversationFrame,
    };
    errdefer parsed.deinit();
    if (parsed.value.schema_version != conversation_schema_version or
        parsed.value.seq == 0 or
        parsed.value.timestamp_ms < 0)
    {
        return error.InvalidConversationFrame;
    }
    validateConversationEventShape(parsed.value.event) catch
        return error.InvalidConversationFrame;
    return parsed;
}

/// Appends borrowed conversational events for one canonical history turn.
/// The caller owns only the destination list storage; event payloads remain
/// valid for the lifetime of `turn`.
pub fn appendHistoryTurnConversationEvents(
    alloc: Allocator,
    events: *std.ArrayList(ConversationEvent),
    turn: types.HistoryTurn,
) !void {
    const initial_len = events.items.len;
    errdefer events.shrinkRetainingCapacity(initial_len);
    switch (turn) {
        .assistant => |entry| {
            try events.append(alloc, .{ .user = .{
                .text = entry.user.text,
                .images = entry.user.images,
                .skills = entry.user.skills,
                .presentation_id = entry.user.presentation_id,
                .root_turn_id = entry.user.root_turn_id,
                .continuation = entry.user.continuation,
                .host_continuation = entry.user.host_continuation,
                .work_id = entry.user.work_id,
                .runtime_context = entry.user.runtime_context,
                .correction = entry.user.correction,
            } });
            try appendExecutionConversationEvents(alloc, events, entry.execution);
            const follows_standalone = entry.execution.tool_steps.len > 0 and
                entry.execution.tool_steps[entry.execution.tool_steps.len - 1].tool_calls.len == 0;
            if (entry.assistant.len > 0 or entry.provider_replay != null or follows_standalone) {
                try events.append(alloc, .{ .assistant = .{ .text = entry.assistant, .created_at_ms = entry.assistant_created_at_ms, .provider_replay = entry.provider_replay } });
            }
            try events.append(alloc, .{ .turn_completed = .{
                .files = entry.execution.files,
                .turn_summary = entry.execution.turn_summary,
                .provider_error = entry.execution.provider_error,
                .checklist = entry.execution.checklist,
                .conversation_pins = entry.execution.conversation_pins,
            } });
        },
        .interrupted => |entry| {
            try events.append(alloc, .{ .user = .{
                .text = entry.user.text,
                .images = entry.user.images,
                .skills = entry.user.skills,
                .presentation_id = entry.user.presentation_id,
                .root_turn_id = entry.user.root_turn_id,
                .continuation = entry.user.continuation,
                .host_continuation = entry.user.host_continuation,
                .work_id = entry.user.work_id,
                .runtime_context = entry.user.runtime_context,
                .correction = entry.user.correction,
            } });
            try appendExecutionConversationEvents(alloc, events, entry.execution);
            if (entry.tool_call) |call| {
                if (entry.execution.tool_steps.len > 0 and
                    entry.execution.tool_steps[entry.execution.tool_steps.len - 1].tool_calls.len == 0)
                {
                    try events.append(alloc, .{ .assistant = .{ .text = "" } });
                }
                try events.append(alloc, .{ .tool_call = .{
                    .call_id = call.id,
                    .tool_name = call.name,
                    .arguments_json = call.arguments_json,
                    .argument_integrity = call.argument_integrity,
                    .provisional_id = call.provisional_id,
                    .provider_result = call.provider_result,
                    .native = call.native,
                    .final_identity = call.final_identity,
                    .provenance = call.provenance,
                    .code_origin = call.code_origin,
                } });
            }
            try events.append(alloc, .{ .interrupted = .{
                .reason = entry.terminal_reason,
                .cancellation_origin = entry.cancellation_origin,
                .partial_text = entry.assistant,
                .assistant_created_at_ms = entry.assistant_created_at_ms,
                .command_replay_ref = interruptedCommandReplayRef(entry),
                .command_replay_bytes = interruptedCommandReplayBytes(entry),
                .command_artifact_ref = if (entry.cancelled_command) |presentation|
                    presentation.command_artifact_handle
                else
                    null,
                .files = entry.execution.files,
                .turn_summary = entry.execution.turn_summary,
                .checklist = entry.execution.checklist,
                .conversation_pins = entry.execution.conversation_pins,
            } });
        },
        .compacted_summary => return error.ConversationCheckpointRequiresSequence,
    }
}

fn interruptedCommandReplayRef(
    entry: types.InterruptedHistoryTurn,
) ?[]const u8 {
    const replay = (entry.cancelled_command orelse return null).output_replay orelse
        return null;
    return switch (replay) {
        .available => |descriptor| descriptor.handle,
        .unavailable => null,
    };
}

fn interruptedCommandReplayBytes(
    entry: types.InterruptedHistoryTurn,
) ?u64 {
    const replay = (entry.cancelled_command orelse return null).output_replay orelse
        return null;
    return switch (replay) {
        .available => |descriptor| @intCast(descriptor.framed_bytes),
        .unavailable => null,
    };
}

fn appendExecutionConversationEvents(
    alloc: Allocator,
    events: *std.ArrayList(ConversationEvent),
    execution: types.ExecutionMemory,
) !void {
    var steering_index: usize = 0;
    var review_index: usize = 0;
    try appendCotReviewsAtBoundary(alloc, events, execution.cot_reviews, &review_index, 0);
    while (steering_index < execution.steering.len and
        execution.steering[steering_index].after_tool_step_count == 0)
    {
        try appendSteeringConversationEvents(alloc, events, execution.steering[steering_index]);
        steering_index += 1;
    }
    for (execution.tool_steps, 0..) |step, step_index| {
        const assistant: []const u8 = step.assistant orelse "";
        const follows_standalone = step_index > 0 and execution.tool_steps[step_index - 1].tool_calls.len == 0;
        if (assistant.len > 0 or step.provider_replay != null or follows_standalone) {
            try events.append(alloc, .{ .assistant = .{
                .text = assistant,
                .created_at_ms = step.assistant_created_at_ms,
                .provider_replay = step.provider_replay,
                .standalone_response = step.tool_calls.len == 0,
            } });
        }
        for (step.tool_calls) |call| {
            try events.append(alloc, .{ .tool_call = .{
                .created_at_ms = step.created_at_ms,
                .call_id = call.id,
                .tool_name = call.name,
                .arguments_json = call.arguments_json,
                .argument_integrity = call.argument_integrity,
                .provisional_id = call.provisional_id,
                .provider_result = call.provider_result,
                .native = call.native,
                .final_identity = call.final_identity,
                .provenance = call.provenance,
                .code_origin = call.code_origin,
            } });
        }
        for (step.tool_results) |result| {
            const artifact_ref = resultArtifactRef(result) orelse
                return error.ConversationArtifactRequired;
            if (result.tool_images.len > 0 and result.tool_image_handle == null) {
                return error.ConversationArtifactRequired;
            }
            try events.append(alloc, .{ .tool_result = .{
                .call_id = result.tool_call_id,
                .tool_name = result.tool_name,
                .status = result.status,
                .artifact_ref = artifact_ref,
                .tool_image_handle = result.tool_image_handle,
                .output_bytes = result.output_bytes,
                .stored_bytes = result.stored_output_bytes,
                .completeness = if (result.truncated) .partial else .complete,
                .preview = result.preview orelse if (result.output.len <= max_conversation_preview_bytes)
                    result.output
                else
                    null,
                .provider_native = result.provider_native,
                .native = result.native,
                .review_feedback = result.review_feedback,
                .created_at_ms = result.created_at_ms,
                .permission_feedback = result.permission_feedback,
                .committed_file_presentation = result.committed_file_presentation,
                .command_replay_ref = resultCommandReplayRef(result),
                .command_replay_bytes = resultCommandReplayBytes(result),
                .command_process_presentation = result.command_process_presentation,
                .terminal_action_presentation = result.terminal_action_presentation,
            } });
        }
        const completed_steps = step_index + 1;
        while (steering_index < execution.steering.len and
            execution.steering[steering_index].after_tool_step_count == completed_steps)
        {
            try appendSteeringConversationEvents(alloc, events, execution.steering[steering_index]);
            steering_index += 1;
        }
        try appendCotReviewsAtBoundary(alloc, events, execution.cot_reviews, &review_index, completed_steps);
    }
    if (steering_index != execution.steering.len) {
        return rejectInvalidConversationEvent("steering-boundary");
    }
    if (review_index != execution.cot_reviews.len) return rejectInvalidConversationEvent("cot-review-boundary");
}

fn appendCotReviewsAtBoundary(alloc: Allocator, events: *std.ArrayList(ConversationEvent), reviews: []const types.PersistedCotReview, index: *usize, boundary: usize) !void {
    while (index.* < reviews.len and reviews[index.*].after_tool_step_count == boundary) : (index.* += 1) {
        const item = reviews[index.*];
        try events.append(alloc, .{ .cot_review = .{
            .signals = item.review.signals,
            .problems = item.review.problems,
            .original_reasoning = item.review.original_reasoning,
            .revised_reasoning = item.review.revised_reasoning,
            .created_at_ms = item.created_at_ms,
        } });
    }
}

fn appendSteeringConversationEvents(
    alloc: Allocator,
    events: *std.ArrayList(ConversationEvent),
    steering: types.PersistedSteering,
) !void {
    if (steering.assistant_prefix) |assistant| {
        if (assistant.len > 0) try events.append(alloc, .{ .assistant = .{ .text = assistant, .created_at_ms = steering.assistant_prefix_created_at_ms } });
    }
    if (steering.text.len > 0) {
        try events.append(alloc, .{ .steering = .{
            .text = steering.text,
            .presentation_id = steering.presentation_id,
            .created_at_ms = steering.created_at_ms,
            .delivery = steering.delivery,
            .host_reminder = steering.host_reminder,
            .host_reminder_notice = steering.host_reminder_notice,
            .root_user_authority = steering.root_user_authority,
        } });
    }
}

fn resultArtifactRef(result: types.PersistedToolResult) ?[]const u8 {
    if (result.output_handle) |handle| return handle;
    const replay = result.command_output_replay orelse return null;
    return switch (replay) {
        .available => |descriptor| descriptor.handle,
        .unavailable => null,
    };
}

fn resultCommandReplayRef(result: types.PersistedToolResult) ?[]const u8 {
    const replay = result.command_output_replay orelse return null;
    return switch (replay) {
        .available => |descriptor| descriptor.handle,
        .unavailable => null,
    };
}

fn resultCommandReplayBytes(result: types.PersistedToolResult) ?u64 {
    const replay = result.command_output_replay orelse return null;
    return switch (replay) {
        .available => |descriptor| @intCast(descriptor.framed_bytes),
        .unavailable => null,
    };
}

pub const PreferencesChanged = struct {
    provider: ?model_provider.ProviderId = null,
    model: ?[]u8 = null,
    effort: ?types.ReasoningEffort = null,
    fast_mode: ?bool = null,

    fn deinit(self: *PreferencesChanged, alloc: Allocator) void {
        if (self.model) |model| mem_utils.free(alloc, model);
        self.* = undefined;
    }
};

pub const WorkspaceRebound = struct {
    previous_workspace_root: []u8,
    workspace_root: []u8,

    fn deinit(self: *WorkspaceRebound, alloc: Allocator) void {
        mem_utils.free(alloc, self.previous_workspace_root);
        mem_utils.free(alloc, self.workspace_root);
        self.* = undefined;
    }
};

pub const HistoryTurnCommitted = struct {
    conversation_language: session.ConversationLanguage,
    total_input_tokens: u64,
    total_output_tokens: u64,
    work_id: ?[]u8 = null,
    turn: session.HistoryTurn,

    fn deinit(self: *HistoryTurnCommitted, alloc: Allocator) void {
        if (self.work_id) |id| mem_utils.free(alloc, id);
        session.freeHistoryTurn(alloc, self.turn);
        self.* = undefined;
    }
};

pub const UsageCheckpointed = struct {
    /// Full cumulative replacement; reducers must not add it to prior usage.
    usage: session_usage.Snapshot,

    fn deinit(self: *UsageCheckpointed, alloc: Allocator) void {
        self.usage.deinit(alloc);
        self.* = undefined;
    }
};

pub const RecoveryCheckpointSet = struct {
    checkpoint: session_codec.RecoveryCheckpoint,

    fn deinit(self: *RecoveryCheckpointSet, alloc: Allocator) void {
        self.checkpoint.deinit(alloc);
        self.* = undefined;
    }
};

pub const RecoveryCheckpointCleared = struct {};

test "conversation transition validates sequence tool identity and checkpoint safety" {
    try validateConversationTransition(.{}, .{
        .seq = 1,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{
            .covers_through_seq = 0,
            .summary = "first-turn checkpoint",
        } },
    });
    const pending = [_]PendingToolCall{.{ .call_id = "call-shell", .tool_name = "shell", .seq = 2 }};
    const state = ConversationStateView{ .last_seq = 2, .pending_tool_calls = &pending };
    try validateConversationTransition(state, .{
        .seq = 3,
        .timestamp_ms = 10,
        .event = .{ .tool_result = .{
            .call_id = "call-shell",
            .tool_name = "shell",
            .status = .success,
            .artifact_ref = "sha256:abc",
            .stored_bytes = 4,
            .completeness = .complete,
            .preview = "done",
        } },
    });
    try std.testing.expectError(error.OrphanToolResult, validateConversationTransition(.{ .last_seq = 2 }, .{
        .seq = 3,
        .timestamp_ms = 10,
        .event = .{ .tool_result = .{
            .call_id = "missing",
            .tool_name = "shell",
            .status = .success,
            .artifact_ref = "sha256:missing",
            .stored_bytes = 0,
            .completeness = .unknown,
        } },
    }));
    try std.testing.expectError(error.UnresolvedToolCall, validateConversationTransition(state, .{
        .seq = 3,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "checkpoint" } },
    }));
    try std.testing.expectError(error.UnresolvedToolCall, validateConversationTransition(state, .{
        .seq = 3,
        .timestamp_ms = 10,
        .event = .{ .turn_completed = .{} },
    }));
    try validateConversationTransition(state, .{
        .seq = 3,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{ .covers_through_seq = 1, .summary = "checkpoint" } },
    });
    const checkpointed = ConversationStateView{ .last_seq = 3, .latest_checkpoint_coverage = 1, .pending_tool_calls = &pending };
    try validateConversationTransition(checkpointed, .{
        .seq = 4,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{ .covers_through_seq = 1, .summary = "same covered prefix" } },
    });
    try std.testing.expectError(error.InvalidCheckpointCoverage, validateConversationTransition(checkpointed, .{
        .seq = 4,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{ .covers_through_seq = 0, .summary = "backwards coverage" } },
    }));
    try std.testing.expectError(error.InvalidCheckpointCoverage, validateConversationTransition(checkpointed, .{
        .seq = 4,
        .timestamp_ms = 10,
        .event = .{ .context_checkpoint = .{ .covers_through_seq = 4, .summary = "future coverage" } },
    }));
    try std.testing.expectError(error.OutOfOrderConversationEvent, validateConversationTransition(state, .{
        .seq = 4,
        .timestamp_ms = 10,
        .event = .{ .assistant = .{ .text = "skipped sequence" } },
    }));
}

test "conversation terminal pins decode only when present" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { plain: []const u8, pinned: []const u8 }{
        .{ .plain = "\"turn_completed\":{}", .pinned = "\"turn_completed\":{\"conversation_pins\":{\"version\":1}}" },
        .{ .plain = "\"interrupted\":{\"reason\":\"cancelled\"}", .pinned = "\"interrupted\":{\"reason\":\"cancelled\",\"conversation_pins\":{\"version\":1}}" },
    };
    for (cases) |case| {
        const plain = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{{s}}}}}\n", .{ conversation_schema_version, case.plain });
        defer alloc.free(plain);
        var decoded = try decodeConversationFrame(alloc, plain);
        defer decoded.deinit();
        const pins = switch (decoded.value.event) {
            .turn_completed => |entry| entry.conversation_pins,
            .interrupted => |entry| entry.conversation_pins,
            else => unreachable,
        };
        try std.testing.expect(pins == null);
        const pinned = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{{s}}}}}\n", .{ conversation_schema_version, case.pinned });
        defer alloc.free(pinned);
        var current = try decodeConversationFrame(alloc, pinned);
        defer current.deinit();
        const saved = switch (current.value.event) {
            .turn_completed => |entry| entry.conversation_pins,
            .interrupted => |entry| entry.conversation_pins,
            else => unreachable,
        };
        try std.testing.expectEqual(@as(u8, 1), saved.?.version);
    }
}

test "conversation cancellation provenance preserves ordinary payload fields" {
    const alloc = std.testing.allocator;
    const encoded = try encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 1,
        .event = .{ .interrupted = .{ .reason = .cancelled } },
    });
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++ ",\"seq\":1,\"timestamp_ms\":1,\"event\":{\"interrupted\":{\"reason\":\"cancelled\",\"partial_text\":null,\"command_replay_ref\":null,\"command_replay_bytes\":null,\"command_artifact_ref\":null,\"files\":[],\"turn_summary\":null}}}\n",
        encoded,
    );
    for (std.enums.values(session.InterruptedTerminalReason)) |reason| {
        const bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"interrupted\":{{\"reason\":\"{s}\"}}}}}}\n", .{ conversation_schema_version, @tagName(reason) });
        defer alloc.free(bytes);
        var decoded = try decodeConversationFrame(alloc, bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(types.CancellationOrigin.turn, decoded.value.event.interrupted.cancellation_origin);
        try std.testing.expectEqual(reason, decoded.value.event.interrupted.reason);
        try validateConversationTransition(.{}, decoded.value);
    }
}

test "conversation cancellation provenance roundtrips history projection with owned strings" {
    const Case = struct {
        fn run(alloc: Allocator, origin: types.CancellationOrigin) !void {
            const turn: types.HistoryTurn = .{ .interrupted = .{
                .user = .{ .text = @constCast("request") },
                .assistant = @constCast("partial"),
                .cancellation_origin = origin,
            } };
            const copy = try session.dupeHistoryTurn(alloc, turn);
            defer session.freeHistoryTurn(alloc, copy);
            var events: std.ArrayList(ConversationEvent) = .empty;
            defer events.deinit(alloc);
            try appendHistoryTurnConversationEvents(alloc, &events, copy);
            try std.testing.expectEqual(@as(usize, 2), events.items.len);
            try std.testing.expectEqual(origin, events.items[1].interrupted.cancellation_origin);
            // This in-memory writer reports injected allocation failure as WriteFailed.
            const encoded = encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 1, .event = events.items[1] }) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            defer alloc.free(encoded);
            try std.testing.expectEqual(origin == .compaction, std.mem.find(u8, encoded, "\"cancellation_origin\"") != null);
            var decoded = try decodeConversationFrame(alloc, encoded);
            defer decoded.deinit();
            try std.testing.expectEqual(origin, decoded.value.event.interrupted.cancellation_origin);
            try std.testing.expectEqual(session.InterruptedTerminalReason.cancelled, decoded.value.event.interrupted.reason);
            try std.testing.expectEqualStrings("partial", decoded.value.event.interrupted.partial_text.?);
            try validateConversationTransition(.{ .last_seq = 1 }, decoded.value);
            const again = encodeConversationFrame(alloc, decoded.value) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            defer alloc.free(again);
            try std.testing.expectEqualStrings(encoded, again);
        }
    };
    for (std.enums.values(types.CancellationOrigin)) |origin| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{origin});
    }
}

test "conversation cancellation provenance rejects invalid values and retains strict unknown fields" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "\"turn\"", "\"compaction\"", "\"unknown\"", "null", "1", "true", "[]", "{}", "\"compaction\",\"future_field\":true" }, 0..) |origin, i| {
        const bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"interrupted\":{{\"reason\":\"cancelled\",\"partial_text\":\"partial\",\"cancellation_origin\":{s}}}}}}}\n", .{ conversation_schema_version, origin });
        defer alloc.free(bytes);
        if (i < 2) {
            var decoded = try decodeConversationFrame(alloc, bytes);
            defer decoded.deinit();
            try std.testing.expectEqual(if (i == 0) types.CancellationOrigin.turn else .compaction, decoded.value.event.interrupted.cancellation_origin);
        } else {
            try std.testing.expectError(error.InvalidConversationFrame, decodeConversationFrame(alloc, bytes));
        }
    }
}
test "review feedback conversation metadata rejects invalid provenance and unknown fields" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { status: []const u8, native: bool, marker: []const u8 }{
        .{ .status = "success", .native = false, .marker = "true" },
        .{ .status = "failure", .native = true, .marker = "true" },
        .{ .status = "failure", .native = false, .marker = "null" },
        .{ .status = "failure", .native = false, .marker = "1" },
        .{ .status = "failure", .native = false, .marker = "\"true\"" },
        .{ .status = "failure", .native = false, .marker = "true,\"unknown_feedback\":true" },
    };
    for (cases) |case| {
        const frame = try std.fmt.allocPrint(
            alloc,
            "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"tool_result\":{{\"call_id\":\"call-review\",\"tool_name\":\"shell\",\"status\":\"{s}\",\"artifact_ref\":\"result.txt\",\"stored_bytes\":0,\"completeness\":\"complete\",\"provider_native\":{},\"review_feedback\":{s}}}}}}}\n",
            .{ conversation_schema_version, case.status, case.native, case.marker },
        );
        defer alloc.free(frame);
        try std.testing.expectError(error.InvalidConversationFrame, decodeConversationFrame(alloc, frame));
    }
    for ([_]bool{ false, true }) |native| {
        try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
            .seq = 1,
            .timestamp_ms = 1,
            .event = .{ .tool_result = .{
                .call_id = "call-review",
                .tool_name = "shell",
                .status = if (native) .failure else .success,
                .artifact_ref = "result.txt",
                .stored_bytes = 0,
                .completeness = .complete,
                .provider_native = native,
                .review_feedback = true,
            } },
        }));
    }
}

test "review feedback conversation metadata defaults to false and is omitted when false" {
    const alloc = std.testing.allocator;
    const frame = try std.fmt.allocPrint(
        alloc,
        "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"tool_result\":{{\"call_id\":\"call-review\",\"tool_name\":\"shell\",\"status\":\"failure\",\"artifact_ref\":\"result.txt\",\"stored_bytes\":0,\"completeness\":\"complete\",\"preview\":\"Security review held this action.\"}}}}}}\n",
        .{conversation_schema_version},
    );
    defer alloc.free(frame);
    var decoded = try decodeConversationFrame(alloc, frame);
    defer decoded.deinit();
    try std.testing.expect(!decoded.value.event.tool_result.review_feedback);
    const encoded = try encodeConversationFrame(alloc, .{
        .seq = decoded.value.seq,
        .timestamp_ms = decoded.value.timestamp_ms,
        .event = decoded.value.event,
    });
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "review_feedback") == null);
    try std.testing.expectEqualStrings("Security review held this action.", decoded.value.event.tool_result.preview.?);
}

test "conversation frame carries a spilled diff content handle" {
    const alloc = std.testing.allocator;
    const encoded = try encodeConversationFrame(alloc, .{
        .seq = 3,
        .timestamp_ms = 7,
        .event = .{ .tool_result = .{
            .call_id = "call-edit",
            .tool_name = "edit_file",
            .status = .success,
            .artifact_ref = "result-edit_file-aaaa.txt",
            .stored_bytes = 6,
            .completeness = .complete,
            .committed_file_presentation = .{
                .path = "src/a.zig",
                .kind = .edited,
                .lines = &.{.{ .kind = .addition, .new_line = 1, .text = "new line" }},
                .additions = 1,
                .deletions = 0,
                .truncated = false,
                .lifecycle_id = .{ .turn_id = 1, .call_id = "call-edit" },
                .content_handle = "diff-0123456789abcdef-0123456789abcdef.json",
            },
        } },
    });
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "\"content_handle\":\"diff-") != null);

    var decoded = try decodeConversationFrame(alloc, encoded);
    defer decoded.deinit();
    const presentation = decoded.value.event.tool_result.committed_file_presentation.?;
    try std.testing.expectEqualStrings("diff-0123456789abcdef-0123456789abcdef.json", presentation.content_handle.?);
    try std.testing.expect(presentation.previous_content == null);
}

test "conversation frames reject invalid diff sources on encode and decode" {
    const alloc = std.testing.allocator;
    for ([_]types.CommittedFilePresentation{
        .{ .path = "src/a.zig", .kind = .edited, .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false, .after_content = "inline", .content_handle = "diff-0123456789abcdef-0123456789abcdef.json" },
        .{ .path = "src/a.zig", .kind = .edited, .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false, .previous_content = "inline", .content_handle = "diff-0123456789abcdef-0123456789abcdef.json" },
        .{ .path = "src/a.zig", .kind = .edited, .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false, .content_handle = "result-shell-0123456789abcdef.txt" },
    }) |presentation| {
        const envelope: ConversationEnvelope = .{
            .seq = 1,
            .timestamp_ms = 1,
            .event = .{ .tool_result = .{
                .call_id = "call-edit",
                .tool_name = "edit_file",
                .status = .success,
                .artifact_ref = "result.txt",
                .stored_bytes = 0,
                .completeness = .complete,
                .committed_file_presentation = presentation,
            } },
        };
        try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, envelope));

        // Bypass the writer's validation to exercise the persisted input boundary.
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer bytes.deinit();
        try std.json.Stringify.value(envelope, .{}, &bytes.writer);
        try bytes.writer.writeByte('\n');
        try std.testing.expectError(error.InvalidConversationFrame, decodeConversationFrame(alloc, bytes.written()));
    }
}

test "conversation frame rejects an oversized diff content handle" {
    const alloc = std.testing.allocator;
    const oversized = "diff-0123456789abcdef-0123456789abcdef.json" ++ ("x" ** 300);
    const frame = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"tool_result\":{{\"call_id\":\"call-edit\",\"tool_name\":\"edit_file\",\"status\":\"success\",\"artifact_ref\":\"result.txt\",\"stored_bytes\":0,\"completeness\":\"complete\",\"committed_file_presentation\":{{\"path\":\"src/a.zig\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"{s}\"}}}}}}}}}}\n", .{ conversation_schema_version, oversized });
    defer alloc.free(frame);
    try std.testing.expectError(error.InvalidConversationFrame, decodeConversationFrame(alloc, frame));
}

test "conversation frame round trips an external tool result reference" {
    const alloc = std.testing.allocator;
    const encoded = try encodeConversationFrame(alloc, .{
        .seq = 7,
        .timestamp_ms = 42,
        .event = .{ .tool_result = .{
            .call_id = "call-shell",
            .tool_name = "shell",
            .status = .success,
            .artifact_ref = "sha256:abcdef",
            .stored_bytes = 4096,
            .completeness = .partial,
            .preview = "bounded preview",
        } },
    });
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.endsWith(u8, encoded, "\n"));

    var decoded = try decodeConversationFrame(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 7), decoded.value.seq);
    try std.testing.expectEqual(@as(i64, 42), decoded.value.timestamp_ms);
    const result = decoded.value.event.tool_result;
    try std.testing.expectEqualStrings("call-shell", result.call_id);
    try std.testing.expectEqualStrings("shell", result.tool_name);
    try std.testing.expectEqualStrings("sha256:abcdef", result.artifact_ref);
    try std.testing.expectEqual(ArtifactCompleteness.partial, result.completeness);
    try std.testing.expectEqualStrings("bounded preview", result.preview.?);
}

test "checkpoint frame round trips snapcompact locators and rejects inline bytes" {
    const alloc = std.testing.allocator;
    const frame = types.ImageAttachment{
        .id = 2,
        .path = @constCast("snapcompact://frame-2"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("images/image-2-bbbbbbbbbbbbbbbb.bin"),
        .snapshot_sha256 = @constCast("b" ** 64),
    };
    const encoded = try encodeConversationFrame(alloc, .{ .seq = 3, .timestamp_ms = 5, .event = .{ .context_checkpoint = .{
        .covers_through_seq = 2,
        .summary = "guide",
        .frames = &.{frame},
    } } });
    defer alloc.free(encoded);
    var decoded = try decodeConversationFrame(alloc, encoded);
    defer decoded.deinit();
    const checkpoint = decoded.value.event.context_checkpoint;
    try std.testing.expectEqual(@as(u64, 2), checkpoint.covers_through_seq);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.frames.len);
    try std.testing.expectEqual(@as(usize, 2), checkpoint.frames[0].id);
    try std.testing.expectEqualStrings("images/image-2-bbbbbbbbbbbbbbbb.bin", checkpoint.frames[0].snapshot_path.?);
    try std.testing.expectEqualStrings("b" ** 64, checkpoint.frames[0].snapshot_sha256.?);

    // Text checkpoint payloads remain unchanged apart from the frame version.
    const plain = try encodeConversationFrame(alloc, .{ .seq = 3, .timestamp_ms = 5, .event = .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "guide" } } });
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++ ",\"seq\":3,\"timestamp_ms\":5,\"event\":{\"context_checkpoint\":{\"covers_through_seq\":2,\"summary\":\"guide\"}}}\n", plain);

    var inline_frame = frame;
    inline_frame.inline_data = @constCast("\x89PNG\r\n\x1a\n");
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{ .seq = 3, .timestamp_ms = 5, .event = .{ .context_checkpoint = .{
        .covers_through_seq = 2,
        .summary = "guide",
        .frames = &.{inline_frame},
    } } }));
}

test "conversation frame preserves reasoning-only assistants" {
    const alloc = std.testing.allocator;
    const replay = types.ProviderReplay{ .source = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\"}]" };
    const encoded = try encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 2, .event = .{ .assistant = .{ .text = "", .provider_replay = replay } } });
    defer alloc.free(encoded);
    var current = try decodeConversationFrame(alloc, encoded);
    defer current.deinit();
    try std.testing.expectEqual(conversation_schema_version, current.value.schema_version);
    try std.testing.expectEqualStrings(replay.parts_json, current.value.event.assistant.provider_replay.?.parts_json);
    try validateConversationTransition(.{ .last_seq = 1 }, current.value);
}

test "conversation frame decoder stays bounded under fuzzed bytes" {
    try std.testing.fuzz({}, fuzzConversationFrame, .{
        .corpus = &.{
            "",
            "{}\n",
            "{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++ "}\n",
            "{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++ ",\"seq\":1,\"timestamp_ms\":0,\"event\":{\"assistant\":{\"text\":\"ok\"}}}\n",
        },
    });
}

fn fuzzConversationFrame(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var decoded = decodeConversationFrame(
        std.testing.allocator,
        buffer[0..len],
    ) catch return;
    decoded.deinit();
}

test "history turn projects to flat conversation events with artifact references" {
    var images = [_]types.ToolImage{.{ .data = @constCast("image bytes"), .mime_type = @constCast("image/png") }};
    var calls = [_]types.ToolCall{.{
        .id = "call-shell",
        .name = "shell",
        .arguments_json = "{\"command\":\"printf done\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-shell"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("done"),
        .output_handle = @constCast("result-shell.txt"),
        .tool_image_handle = @constCast("image-result-shell.txt"),
        .tool_images = &images,
        .output_bytes = 4,
        .stored_output_bytes = 4,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("I will run it."),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const turn = types.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("Run the command.") },
        .assistant = @constCast("It completed."),
        .execution = .{ .tool_steps = &steps },
    } };
    var events: std.ArrayList(ConversationEvent) = .empty;
    defer events.deinit(std.testing.allocator);

    try appendHistoryTurnConversationEvents(std.testing.allocator, &events, turn);

    try std.testing.expectEqual(@as(usize, 6), events.items.len);
    try std.testing.expectEqualStrings("Run the command.", events.items[0].user.text);
    try std.testing.expectEqualStrings("I will run it.", events.items[1].assistant.text);
    try std.testing.expectEqualStrings("call-shell", events.items[2].tool_call.call_id);
    try std.testing.expectEqualStrings("result-shell.txt", events.items[3].tool_result.artifact_ref);
    try std.testing.expectEqualStrings("image-result-shell.txt", events.items[3].tool_result.tool_image_handle.?);
    const encoded = try encodeConversationFrame(std.testing.allocator, .{
        .seq = 4,
        .timestamp_ms = 1,
        .event = events.items[3],
    });
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "image bytes") == null);
    var decoded = try decodeConversationFrame(std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("image-result-shell.txt", decoded.value.event.tool_result.tool_image_handle.?);
    try std.testing.expectEqualStrings("It completed.", events.items[4].assistant.text);
    try std.testing.expect(events.items[5] == .turn_completed);
    results[0].tool_image_handle = null;
    try std.testing.expectError(error.ConversationArtifactRequired, appendHistoryTurnConversationEvents(std.testing.allocator, &events, turn));
}

test "user conversation frames carry stamped runtime context and omit it when absent" {
    const alloc = std.testing.allocator;
    const context = "<runtime_context>\ncwd: /repo\n</runtime_context>";
    const turn = types.HistoryTurn{ .interrupted = .{
        .user = .{ .text = @constCast("continue"), .runtime_context = @constCast(context) },
    } };
    var events: std.ArrayList(ConversationEvent) = .empty;
    defer events.deinit(alloc);
    try appendHistoryTurnConversationEvents(alloc, &events, turn);
    try std.testing.expectEqualStrings(context, events.items[0].user.runtime_context.?);

    const stamped = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = events.items[0] });
    defer alloc.free(stamped);
    var decoded = try decodeConversationFrame(alloc, stamped);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("continue", decoded.value.event.user.text);
    try std.testing.expectEqualStrings(context, decoded.value.event.user.runtime_context.?);

    const plain = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = .{ .user = .{ .text = "continue" } } });
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(
        "{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++
            ",\"seq\":1,\"timestamp_ms\":1,\"event\":{\"user\":{\"text\":\"continue\",\"images\":[],\"work_id\":null}}}\n",
        plain,
    );
    var plain_decoded = try decodeConversationFrame(alloc, plain);
    defer plain_decoded.deinit();
    try std.testing.expect(plain_decoded.value.event.user.runtime_context == null);

    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 1,
        .event = .{ .user = .{ .text = "continue", .runtime_context = "" } },
    }));
}

test "user conversation skills survive owned decode and absent legacy metadata" {
    const alloc = std.testing.allocator;
    const user: types.UserTurn = .{
        .text = @constCast("literal prompt"),
        .skills = &.{ "review", "zig" },
        .presentation_id = "queued:1",
        .root_turn_id = 42,
    };
    const turns = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = user, .assistant = @constCast("answer") } },
        .{ .interrupted = .{ .user = user } },
    };
    for (turns) |turn| {
        var events: std.ArrayList(ConversationEvent) = .empty;
        defer events.deinit(alloc);
        try appendHistoryTurnConversationEvents(alloc, &events, turn);
        const bytes = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = events.items[0] });
        defer alloc.free(bytes);
        try std.testing.checkAllAllocationFailures(alloc, struct {
            fn check(a: Allocator, input: []const u8) !void {
                const copy = blk: {
                    var decoded = try decodeConversationFrame(a, input);
                    defer decoded.deinit();
                    const value = decoded.value.event.user;
                    break :blk try types.dupeUserTurn(a, .{
                        .text = @constCast(value.text),
                        .skills = value.skills,
                        .presentation_id = value.presentation_id,
                        .root_turn_id = value.root_turn_id,
                    });
                };
                defer types.freeUserTurn(a, copy);
                try std.testing.expectEqual(@as(usize, 2), copy.skills.len);
                try std.testing.expectEqualStrings("review", copy.skills[0]);
                try std.testing.expectEqualStrings("zig", copy.skills[1]);
                try std.testing.expectEqualStrings("queued:1", copy.presentation_id.?);
                try std.testing.expectEqual(@as(?u64, 42), copy.root_turn_id);
            }
        }.check, .{bytes});
    }
    const bytes = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = .{ .user = .{ .text = "use $review" } } });
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"skills\"") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"presentation_id\"") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"root_turn_id\"") == null);
    var legacy = try decodeConversationFrame(alloc, bytes);
    defer legacy.deinit();
    try std.testing.expectEqual(@as(usize, 0), legacy.value.event.user.skills.len);
    try std.testing.expect(legacy.value.event.user.presentation_id == null);
    try std.testing.expect(legacy.value.event.user.root_turn_id == null);
    for ([_][]const u8{ "", "../review" }) |invalid| {
        try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
            .seq = 1,
            .timestamp_ms = 1,
            .event = .{ .user = .{ .text = "literal prompt", .skills = &.{invalid} } },
        }));
    }
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 1,
        .event = .{ .user = .{ .text = "literal prompt", .root_turn_id = 0 } },
    }));
}

test "steering frames omit runtime presentation identity without authority changes" {
    const alloc = std.testing.allocator;
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast("same update"),
        .presentation_id = "draft-origin-8",
        .after_tool_step_count = 0,
        .root_user_authority = true,
    }};
    var events: std.ArrayList(ConversationEvent) = .empty;
    defer events.deinit(alloc);
    try appendHistoryTurnConversationEvents(alloc, &events, .{ .interrupted = .{
        .user = .{ .text = @constCast("request") },
        .execution = .{ .steering = &steering },
    } });
    const event = for (events.items) |event| {
        if (event == .steering) break event;
    } else return error.TestExpectedSteeringFrame;
    try std.testing.expectEqualStrings("draft-origin-8", event.steering.presentation_id.?);
    const bytes = try encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 1, .event = event });
    defer alloc.free(bytes);
    var decoded = try decodeConversationFrame(alloc, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("same update", decoded.value.event.steering.text);
    try std.testing.expect(decoded.value.event.steering.presentation_id == null);
    try std.testing.expect(std.mem.find(u8, bytes, "presentation_id") == null);
    try std.testing.expect(decoded.value.event.steering.root_user_authority);
    const legacy = try encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 1, .event = .{ .steering = .{ .text = "same update" } } });
    defer alloc.free(legacy);
    try std.testing.expect(std.mem.find(u8, legacy, "presentation_id") == null);
    var restored_legacy = try decodeConversationFrame(alloc, legacy);
    defer restored_legacy.deinit();
    try std.testing.expect(restored_legacy.value.event.steering.presentation_id == null);
    try std.testing.expect(!restored_legacy.value.event.steering.root_user_authority);
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 2,
        .timestamp_ms = 1,
        .event = .{ .steering = .{ .text = "same update", .presentation_id = "" } },
    }));
}

test "user conversation frames carry prompt correction metadata and omit it when absent" {
    const alloc = std.testing.allocator;
    const edits = [_]types.PromptEdit{.{ .from = "teh", .to = "the" }};
    const turn = types.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("fix the bug"), .correction = .{ .original = "fix teh bug", .edits = &edits } },
        .assistant = @constCast("ok"),
    } };
    var events: std.ArrayList(ConversationEvent) = .empty;
    defer events.deinit(alloc);
    try appendHistoryTurnConversationEvents(alloc, &events, turn);
    try std.testing.expectEqualStrings("fix teh bug", events.items[0].user.correction.?.original);

    const corrected = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = events.items[0] });
    defer alloc.free(corrected);
    var decoded = try decodeConversationFrame(alloc, corrected);
    defer decoded.deinit();
    const user = decoded.value.event.user;
    try std.testing.expectEqualStrings("fix the bug", user.text);
    try std.testing.expectEqualStrings("fix teh bug", user.correction.?.original);
    try std.testing.expectEqual(@as(usize, 1), user.correction.?.edits.len);
    try std.testing.expectEqualStrings("teh", user.correction.?.edits[0].from);
    try std.testing.expectEqualStrings("the", user.correction.?.edits[0].to);

    const without_correction = "{\"schema_version\":" ++ std.fmt.comptimePrint("{d}", .{conversation_schema_version}) ++
        ",\"seq\":1,\"timestamp_ms\":1,\"event\":{\"user\":{\"text\":\"plain\",\"images\":[],\"work_id\":null}}}\n";
    var plain_user = try decodeConversationFrame(alloc, without_correction);
    defer plain_user.deinit();
    try std.testing.expect(plain_user.value.event.user.correction == null);
    const reencoded = try encodeConversationFrame(alloc, plain_user.value);
    defer alloc.free(reencoded);
    try std.testing.expectEqualStrings(without_correction, reencoded);

    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 1,
        .event = .{ .user = .{ .text = "x", .correction = .{ .original = "" } } },
    }));
}

test "user conversation frames preserve typed host origin without interpreting text" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |host_continuation| {
        const user: types.UserTurn = .{ .text = @constCast("Report the background result."), .host_continuation = host_continuation };
        const turns = [_]types.HistoryTurn{
            .{ .assistant = .{ .user = user, .assistant = @constCast("Reported.") } },
            .{ .interrupted = .{ .user = user } },
        };
        for (turns) |turn| {
            var events: std.ArrayList(ConversationEvent) = .empty;
            defer events.deinit(alloc);
            try appendHistoryTurnConversationEvents(alloc, &events, turn);
            const bytes = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = events.items[0] });
            defer alloc.free(bytes);
            var decoded = try decodeConversationFrame(alloc, bytes);
            defer decoded.deinit();
            try std.testing.expectEqual(host_continuation, decoded.value.event.user.host_continuation);
            try std.testing.expectEqualStrings(user.text, decoded.value.event.user.text);
        }
    }
}

test "steering frames preserve explicit user authority and reject host conflicts" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |authority| {
        const bytes = try encodeConversationFrame(alloc, .{
            .seq = 1,
            .timestamp_ms = 1,
            .event = .{ .steering = .{ .text = "same update", .root_user_authority = authority } },
        });
        defer alloc.free(bytes);
        var decoded = try decodeConversationFrame(alloc, bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(authority, decoded.value.event.steering.root_user_authority);
        try std.testing.expectEqual(authority, std.mem.find(u8, bytes, "root_user_authority") != null);
    }
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 1,
        .event = .{ .steering = .{
            .text = "same update",
            .root_user_authority = true,
            .host_reminder = .{ .kind = .background_turn_result, .id = "same-text" },
        } },
    }));
}

test "conversation frames retain raw steering delivery and turn continuation" {
    const alloc = std.testing.allocator;
    for (std.enums.values(types.SteeringDeliveryForm)) |delivery| {
        for ([_]bool{ false, true }) |continuation| {
            var steering = [_]types.PersistedSteering{.{ .text = @constCast("raw update"), .after_tool_step_count = 0, .delivery = delivery }};
            const user: types.UserTurn = .{ .text = @constCast("raw prompt"), .continuation = continuation };
            const turns = [_]types.HistoryTurn{
                .{ .assistant = .{ .user = user, .assistant = @constCast("answer"), .execution = .{ .steering = &steering } } },
                .{ .interrupted = .{ .user = user, .execution = .{ .steering = &steering } } },
            };
            for (turns) |turn| {
                var events: std.ArrayList(ConversationEvent) = .empty;
                defer events.deinit(alloc);
                try appendHistoryTurnConversationEvents(alloc, &events, turn);
                const user_bytes = try encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 1, .event = events.items[0] });
                defer alloc.free(user_bytes);
                var user_frame = try decodeConversationFrame(alloc, user_bytes);
                defer user_frame.deinit();
                try std.testing.expectEqual(continuation, user_frame.value.event.user.continuation);
                try std.testing.expectEqualStrings("raw prompt", user_frame.value.event.user.text);
                try std.testing.expectEqual(continuation, std.mem.find(u8, user_bytes, "\"continuation\"") != null);
                const steering_bytes = try encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 1, .event = events.items[1] });
                defer alloc.free(steering_bytes);
                var steering_frame = try decodeConversationFrame(alloc, steering_bytes);
                defer steering_frame.deinit();
                try std.testing.expectEqual(delivery, steering_frame.value.event.steering.delivery);
                try std.testing.expectEqualStrings("raw update", steering_frame.value.event.steering.text);
                try std.testing.expect(!steering_frame.value.event.steering.root_user_authority);
                try std.testing.expectEqual(delivery != .plain, std.mem.find(u8, steering_bytes, "\"delivery\"") != null);
            }
        }
    }
}

test "conversation frames default steering delivery and user continuation and reject invalid values" {
    const alloc = std.testing.allocator;
    const user_bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"user\":{{\"text\":\"raw prompt\",\"images\":[],\"work_id\":null}}}}}}\n", .{conversation_schema_version});
    defer alloc.free(user_bytes);
    var user = try decodeConversationFrame(alloc, user_bytes);
    defer user.deinit();
    try std.testing.expect(!user.value.event.user.continuation);
    const steering_bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":2,\"timestamp_ms\":1,\"event\":{{\"steering\":{{\"text\":\"<user_steering>literal</user_steering>\",\"root_user_authority\":true}}}}}}\n", .{conversation_schema_version});
    defer alloc.free(steering_bytes);
    var steering = try decodeConversationFrame(alloc, steering_bytes);
    defer steering.deinit();
    try std.testing.expectEqual(types.SteeringDeliveryForm.plain, steering.value.event.steering.delivery);
    try std.testing.expect(steering.value.event.steering.root_user_authority);
    try std.testing.expectEqualStrings("<user_steering>literal</user_steering>", steering.value.event.steering.text);
    for ([_][]const u8{ "null", "true", "0", "1", "2", "\"1\"", "\"queued\"", "\"future\"" }) |invalid| {
        const bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"steering\":{{\"text\":\"raw update\",\"delivery\":{s}}}}}}}\n", .{ conversation_schema_version, invalid });
        defer alloc.free(bytes);
        const result: anyerror!void = blk: {
            var decoded = decodeConversationFrame(alloc, bytes) catch |err| break :blk err;
            defer decoded.deinit();
            break :blk {};
        };
        try std.testing.expectError(error.InvalidConversationFrame, result);
    }
    for ([_][]const u8{ "null", "1", "\"true\"" }) |invalid| {
        const bytes = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"user\":{{\"text\":\"raw prompt\",\"continuation\":{s}}}}}}}\n", .{ conversation_schema_version, invalid });
        defer alloc.free(bytes);
        const result: anyerror!void = blk: {
            var decoded = decodeConversationFrame(alloc, bytes) catch |err| break :blk err;
            defer decoded.deinit();
            break :blk {};
        };
        try std.testing.expectError(error.InvalidConversationFrame, result);
    }
    const old = try std.fmt.allocPrint(alloc, "{{\"schema_version\":{d},\"seq\":1,\"timestamp_ms\":1,\"event\":{{\"user\":{{\"text\":\"old\"}}}}}}\n", .{conversation_schema_version - 1});
    defer alloc.free(old);
    try std.testing.expectError(error.InvalidConversationFrame, decodeConversationFrame(alloc, old));
}

test "snapcompact checkpoint source survives event round trip including empty partitions" {
    const alloc = std.testing.allocator;
    for ([_]types.SnapcompactArchive{
        .{ .source_text = "### Assistant\n> archived fact\n", .initial_request = "original intent" },
        .{ .source_text = "", .initial_request = "request only" },
        .{ .source_text = "legacy continuation", .initial_request = "" },
    }) |archive| {
        const encoded = try encodeConversationFrame(alloc, .{ .seq = 3, .timestamp_ms = 5, .event = .{ .context_checkpoint = .{
            .covers_through_seq = 2,
            .summary = "guide",
            .snapcompact_archive = archive,
        } } });
        defer alloc.free(encoded);
        var decoded = try decodeConversationFrame(alloc, encoded);
        defer decoded.deinit();
        const restored = decoded.value.event.context_checkpoint.snapcompact_archive.?;
        try std.testing.expectEqualStrings(archive.source_text, restored.source_text);
        try std.testing.expectEqualStrings(archive.initial_request, restored.initial_request);
    }
}

test "conversation batch frame encoding matches standalone bytes without frame allocations" {
    const alloc = std.testing.allocator;
    const events = [_]ConversationEvent{
        .{ .user = .{ .text = "quoted \"request\"\n", .runtime_context = "context" } },
        .{ .assistant = .{ .text = "standalone", .standalone_response = true } },
        .{ .tool_call = .{ .call_id = "call", .tool_name = "shell", .arguments_json = "{}" } },
        .{ .tool_result = .{ .call_id = "call", .tool_name = "shell", .status = .success, .artifact_ref = "sha256:output", .stored_bytes = 4, .completeness = .complete, .preview = "done" } },
        .{ .steering = .{ .text = "human update" } },
        .{ .turn_completed = .{} },
        .{ .interrupted = .{ .reason = .cancelled, .partial_text = "partial", .cancellation_origin = .compaction } },
        .{ .context_checkpoint = .{ .covers_through_seq = 6, .summary = "summary", .snapcompact_archive = .{ .source_text = "archive", .initial_request = "request" } } },
    };
    var tracking = std.testing.FailingAllocator.init(alloc, .{});
    var batch: std.Io.Writer.Allocating = .init(tracking.allocator());
    defer mem_utils.deinitWriter(&batch);
    // Reserve through the public writer interface, then refuse all further
    // allocations. Encoding each event must use this buffer directly.
    try batch.writer.writeAll(" " ** 8192);
    batch.clearRetainingCapacity();
    const allocations = tracking.alloc_index;
    tracking.fail_index = allocations;
    for (events, 0..) |event, index| {
        const envelope: ConversationEnvelope = .{ .seq = index + 1, .timestamp_ms = 10, .event = event };
        var expected: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&expected);
        // This is the original frame serialization, independent of the new
        // convenience wrapper and batched encoder sharing an implementation.
        try std.json.Stringify.value(envelope, .{}, &expected.writer);
        try expected.writer.writeByte('\n');
        const standalone = try encodeConversationFrame(alloc, envelope);
        defer alloc.free(standalone);
        const start = batch.written().len;
        try appendConversationFrame(&batch, envelope);
        try std.testing.expectEqualSlices(u8, expected.written(), batch.written()[start..]);
        try std.testing.expectEqualSlices(u8, standalone, batch.written()[start..]);
        var decoded = try decodeConversationFrame(alloc, batch.written()[start..]);
        defer decoded.deinit();
        try std.testing.expectEqual(envelope.seq, decoded.value.seq);
    }
    try std.testing.expectEqual(allocations, tracking.alloc_index);
}

test "indexed conversation transition validation matches borrowed pending calls" {
    const alloc = std.testing.allocator;
    const pending = [_]PendingToolCall{
        .{ .call_id = "later", .tool_name = "shell", .seq = 4 },
        .{ .call_id = "earlier", .tool_name = "read_file", .seq = 2 },
    };
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(alloc);
    for (pending, 0..) |call, position| try index.put(alloc, call.call_id, position);
    const Case = struct { event: ConversationEvent, expected: ?ConversationTransitionError = null };
    const cases = [_]Case{
        .{ .event = .{ .tool_call = .{ .call_id = "new", .tool_name = "shell", .arguments_json = "{}" } } },
        .{ .event = .{ .tool_call = .{ .call_id = "earlier", .tool_name = "read_file", .arguments_json = "{}" } }, .expected = error.DuplicateToolCall },
        .{ .event = .{ .tool_result = .{ .call_id = "earlier", .tool_name = "read_file", .status = .success, .artifact_ref = "sha256:output", .stored_bytes = 0, .completeness = .complete } } },
        .{ .event = .{ .tool_result = .{ .call_id = "later", .tool_name = "read_file", .status = .success, .artifact_ref = "sha256:output", .stored_bytes = 0, .completeness = .complete } }, .expected = error.ToolIdentityMismatch },
        .{ .event = .{ .tool_result = .{ .call_id = "absent", .tool_name = "shell", .status = .success, .artifact_ref = "sha256:output", .stored_bytes = 0, .completeness = .complete } }, .expected = error.OrphanToolResult },
        .{ .event = .{ .context_checkpoint = .{ .covers_through_seq = 1, .summary = "unchanged safe cut" } } },
        .{ .event = .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "unresolved earlier call" } }, .expected = error.UnresolvedToolCall },
        .{ .event = .{ .context_checkpoint = .{ .covers_through_seq = 0, .summary = "backwards" } }, .expected = error.InvalidCheckpointCoverage },
        .{ .event = .{ .context_checkpoint = .{ .covers_through_seq = 5, .summary = "future" } }, .expected = error.InvalidCheckpointCoverage },
        .{ .event = .{ .turn_completed = .{} }, .expected = error.UnresolvedToolCall },
        .{ .event = .{ .interrupted = .{ .reason = .cancelled } } },
    };
    for ([_]bool{ false, true }) |indexed| {
        const state: ConversationStateView = .{
            .last_seq = 4,
            .latest_checkpoint_coverage = 1,
            .pending_tool_calls = &pending,
            .pending_tool_call_index = if (indexed) &index else null,
        };
        for (cases) |case| {
            const envelope: ConversationEnvelope = .{ .seq = 5, .timestamp_ms = 10, .event = case.event };
            if (case.expected) |expected| {
                try std.testing.expectError(expected, validateConversationTransition(state, envelope));
            } else {
                try validateConversationTransition(state, envelope);
            }
        }
    }
}

test "CoT review frames preserve audit fields without model events" {
    const alloc = std.testing.allocator;
    const review: types.CotReview = .{
        .signals = .{ .conflict = 0.7, .overthinking = 0.2 },
        .problems = &.{.{ .type = .premature_stop, .quote = "stop", .evidence = "The task is actionable." }},
        .original_reasoning = "I will stop.",
        .revised_reasoning = "I will inspect the next file.",
    };
    var reviews = [_]types.PersistedCotReview{.{ .review = review, .created_at_ms = 123 }};
    var events: std.ArrayList(ConversationEvent) = .empty;
    defer events.deinit(alloc);
    try appendHistoryTurnConversationEvents(alloc, &events, .{ .assistant = .{
        .user = .{ .text = @constCast("Continue working.") },
        .assistant = @constCast("Result"),
        .execution = .{ .cot_reviews = &reviews },
    } });
    try std.testing.expectEqual(@as(usize, 4), events.items.len);
    try std.testing.expect(events.items[1] == .cot_review);
    const bytes = try encodeConversationFrame(alloc, .{ .seq = 2, .timestamp_ms = 123, .event = events.items[1] });
    defer alloc.free(bytes);
    var decoded = try decodeConversationFrame(alloc, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(review, decoded.value.event.cot_review.review());
    var invalid = decoded.value;
    invalid.event.cot_review.signals.conflict = 1.1;
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, invalid));
}

test "tool_result conversation frame accepts 50 KiB stored result preview and rejects oversized preview" {
    const io_mod = @import("../shared/io.zig");
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const payload = try alloc.alloc(u8, 50 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'a');
    @memcpy(payload[0..10], "HEAD_50KB\n");
    @memcpy(payload[payload.len - 10 ..], "\nTAIL_50KB");

    const prepared = try result_store.prepare(
        alloc,
        dir,
        "call-50k",
        "web_fetch",
        payload.len,
        payload,
        64 * 1024,
    );
    defer alloc.free(prepared.model_output);
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));

    try std.testing.expect(prepared.memory.truncated);
    const preview = prepared.memory.preview.?;
    try std.testing.expect(preview.len > 15 * 1024);
    try std.testing.expect(preview.len <= max_conversation_preview_bytes);

    const encoded = try encodeConversationFrame(alloc, .{
        .seq = 1,
        .timestamp_ms = 100,
        .event = .{ .tool_result = .{
            .call_id = "call-50k",
            .tool_name = "web_fetch",
            .status = .success,
            .artifact_ref = prepared.memory.output_handle.?,
            .output_bytes = payload.len,
            .stored_bytes = payload.len,
            .completeness = .partial,
            .preview = preview,
        } },
    });
    defer alloc.free(encoded);

    var decoded = try decodeConversationFrame(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqualStrings(preview, decoded.value.event.tool_result.preview.?);

    const oversized = try alloc.alloc(u8, max_conversation_preview_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.InvalidConversationEvent, encodeConversationFrame(alloc, .{
        .seq = 2,
        .timestamp_ms = 101,
        .event = .{ .tool_result = .{
            .call_id = "call-50k-over",
            .tool_name = "web_fetch",
            .status = .success,
            .artifact_ref = prepared.memory.output_handle.?,
            .output_bytes = payload.len,
            .stored_bytes = payload.len,
            .completeness = .partial,
            .preview = oversized,
        } },
    }));
}
