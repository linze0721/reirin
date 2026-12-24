const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const assistant_wrap = @import("assistant_wrap.zig");
const transcript_measure = @import("transcript_measure.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const input_visual_layout = @import("../input/visual_layout.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const ansi = @import("../../core/agent/presentation/ansi.zig");
const code_highlight = @import("../../core/agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../../core/agent/presentation/code_highlight_languages.zig");
const ui_render = @import("../render.zig");
const turn_outline_presentation = @import("turn_outline_presentation.zig");
const subagent_detail = @import("../../core/subagent/detail_view.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const mermaid_render = @import("../diagram/render.zig");
const io_mod = @import("../../core/shared/io.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const evidence_card_notice = @import("../transcript/evidence_card_notice.zig");
const payload_compression = @import("../transcript/payload_compression.zig");
const localized_text = @import("../../core/i18n/localized_text.zig");
const ui_visual = @import("../visual/root.zig");
const visual_draw = @import("../visual/draw.zig");

const Allocator = std.mem.Allocator;

pub const WalkResult = transcript_measure.WalkResult;
pub const walkText = transcript_measure.walkText;
pub const nextCursorColForLine = transcript_measure.nextCursorColForLine;
pub const skipVisualRowsInLine = transcript_measure.skipVisualRowsInLine;
pub const visualRowsForLine = transcript_measure.visualRowsForLine;

pub const CommandOutputDisplayState = struct {
    open_block: ?usize = null,
    open_command_block: ?usize = null,
};

pub const CodeHighlightTheme = code_highlight.Theme;

pub const Styles = struct {
    locale: i18n.Locale = .en,
    system_notice_label_style: []const u8 = "",
    system_notice_text_style: []const u8 = "",
    reset_style: []const u8 = "",
    dim_style: []const u8 = "",
    red_style: []const u8 = "",
    notice_information_style: []const u8 = "",
    notice_success_style: []const u8 = "",
    notice_warning_style: []const u8 = "",
    notice_error_style: []const u8 = "",
    notice_cancelled_style: []const u8 = "",
    code_highlight_theme: CodeHighlightTheme = .dark,
};

pub const ToolFallbackDisposition = enum {
    completion_unreported,
    not_executed,
};

pub const ToolDetailRecord = struct {
    entry_id: u32,
    // Recorded identities are archival and cannot pin live output.
    origin: enum { live, recorded } = .live,
    created_at_ms: i64 = 0,
    /// When a live call settled; with `created_at_ms` it gives the call duration.
    settled_at_ms: i64 = 0,
    tool_name: []u8,
    captured_command: bool = false,
    /// Cached from call arguments at admission/replay; progress never reparses them.
    execution_subagent: bool = false,
    anonymous_subagent: bool = false,
    activity_kind: ?types.ToolActivityKind = null,
    arguments_json: ?[]u8 = null,
    compressed_arguments: ?payload_compression.CompressedBytes = null,
    command_display: ?[]u8 = null,
    command_action_label: ?[]u8 = null,
    result: ?[]u8 = null,
    compressed_result: ?payload_compression.CompressedBytes = null,
    result_handle: ?[]u8 = null,
    command_artifact_handle: ?[]u8 = null,
    command_output_replay: ?types.CommandOutputReplay = null,
    /// The host's full command output, fetched through block detail by a
    /// daemon client that has no session storage of its own.
    command_output_text: ?[]u8 = null,
    compressed_command_output_text: ?payload_compression.CompressedBytes = null,
    /// The host could not read the saved result; `result` is its preview.
    result_unavailable: bool = false,
    command_process_presentation: ?types.CommandProcessPresentation = null,
    outcome: ?types.ToolOutcomeKind = null,
    fallback_disposition: ?ToolFallbackDisposition = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    presentation_group_id: ?types.ToolPresentationGroupId = null,
    command_output_entry_id: ?u32 = null,
    /// Subagent call state attached only to full-transcript page snapshots;
    /// live records never carry it. Owned by the record.
    subagent: ?*subagent_detail.Snapshot = null,

    pub fn isCapturedCommand(self: ToolDetailRecord) bool {
        // Hand-built details and restored records may predate the explicit
        // classifier. Preserve their historical presentation contract.
        return self.captured_command or std.mem.eql(u8, self.tool_name, "run_command");
    }

    pub fn compressColdPayloads(self: *ToolDetailRecord, alloc: std.mem.Allocator) void {
        if (self.arguments_json) |value| {
            if (self.compressed_arguments == null) {
                if (payload_compression.CompressedBytes.compress(alloc, value) catch null) |compressed| {
                    self.compressed_arguments = compressed;
                    mem_utils.free(alloc, value);
                    self.arguments_json = null;
                }
            }
        }
        if (self.result) |value| {
            if (self.compressed_result == null) {
                if (payload_compression.CompressedBytes.compress(alloc, value) catch null) |compressed| {
                    self.compressed_result = compressed;
                    mem_utils.free(alloc, value);
                    self.result = null;
                }
            }
        }
        if (self.command_output_text) |value| {
            if (self.compressed_command_output_text == null) {
                if (payload_compression.CompressedBytes.compress(alloc, value) catch null) |compressed| {
                    self.compressed_command_output_text = compressed;
                    mem_utils.free(alloc, value);
                    self.command_output_text = null;
                }
            }
        }
    }

    pub fn loadArguments(self: ToolDetailRecord, alloc: std.mem.Allocator) !?payload_compression.BorrowedOrOwned {
        if (self.arguments_json) |value| {
            return .{ .bytes = value, .owned = false };
        }
        if (self.compressed_arguments) |value| {
            return .{ .bytes = try value.decompress(alloc), .owned = true };
        }
        return null;
    }

    pub fn loadResult(self: ToolDetailRecord, alloc: std.mem.Allocator) !?payload_compression.BorrowedOrOwned {
        if (self.result) |value| {
            return .{ .bytes = value, .owned = false };
        }
        if (self.compressed_result) |value| {
            return .{ .bytes = try value.decompress(alloc), .owned = true };
        }
        return null;
    }

    pub fn loadCommandOutputText(self: ToolDetailRecord, alloc: std.mem.Allocator) !?payload_compression.BorrowedOrOwned {
        if (self.command_output_text) |value| {
            return .{ .bytes = value, .owned = false };
        }
        if (self.compressed_command_output_text) |value| {
            return .{ .bytes = try value.decompress(alloc), .owned = true };
        }
        return null;
    }

    pub fn hasArguments(self: ToolDetailRecord) bool {
        return self.arguments_json != null or self.compressed_arguments != null;
    }

    pub fn hasResult(self: ToolDetailRecord) bool {
        return self.result != null or self.compressed_result != null;
    }

    pub fn hasCommandOutputText(self: ToolDetailRecord) bool {
        return self.command_output_text != null or self.compressed_command_output_text != null;
    }

    pub fn retainedPayloadBytes(self: ToolDetailRecord) usize {
        var total = self.tool_name.len;
        if (self.arguments_json) |value| total +|= value.len;
        if (self.compressed_arguments) |value| total +|= value.data.len;
        if (self.command_display) |value| total +|= value.len;
        if (self.command_action_label) |value| total +|= value.len;
        if (self.result) |value| total +|= value.len;
        if (self.compressed_result) |value| total +|= value.data.len;
        if (self.result_handle) |value| total +|= value.len;
        if (self.command_artifact_handle) |value| total +|= value.len;
        if (self.command_output_text) |value| total +|= value.len;
        if (self.compressed_command_output_text) |value| total +|= value.data.len;
        if (self.command_output_replay) |replay| switch (replay) {
            .available => |value| total +|= value.handle.len,
            .unavailable => {},
        };
        if (self.lifecycle_id) |value| total +|= value.call_id.len;
        return total;
    }

    pub fn deinit(self: *ToolDetailRecord, alloc: std.mem.Allocator) void {
        mem_utils.free(alloc, self.tool_name);
        if (self.arguments_json) |value| mem_utils.free(alloc, value);
        if (self.compressed_arguments) |*value| value.deinit(alloc);
        if (self.command_display) |value| mem_utils.free(alloc, value);
        if (self.command_action_label) |value| mem_utils.free(alloc, value);
        if (self.result) |value| mem_utils.free(alloc, value);
        if (self.compressed_result) |*value| value.deinit(alloc);
        if (self.result_handle) |value| mem_utils.free(alloc, value);
        if (self.command_artifact_handle) |value| mem_utils.free(alloc, value);
        if (self.command_output_text) |value| mem_utils.free(alloc, value);
        if (self.compressed_command_output_text) |*value| value.deinit(alloc);
        if (self.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (self.lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
        if (self.subagent) |snapshot| {
            snapshot.deinit(alloc);
            alloc.destroy(snapshot);
        }
        self.* = undefined;
    }
};

pub const FullDetailAppend = struct {
    attached: bool = false,
    ends_with_newline: bool = false,
};

pub const FullPresentationSink = struct {
    context: *anyopaque,
    skip_entry: *const fn (context: *anyopaque, entry: TranscriptEntry, index: usize) bool,
    override_kind: *const fn (context: *anyopaque, entry: TranscriptEntry) ?TranscriptBlockKind,
    append_override: *const fn (context: *anyopaque, entry: TranscriptEntry, out: *std.Io.Writer.Allocating) anyerror!bool,
    before_entry: *const fn (context: *anyopaque, entry_id: u32, out: *std.Io.Writer.Allocating) anyerror!void,
    append_detail: *const fn (context: *anyopaque, entry_id: u32, out: *std.Io.Writer.Allocating) anyerror!FullDetailAppend,
    append_entry: ?*const fn (context: *anyopaque, entry: TranscriptEntry, bytes: []const u8, out: *std.Io.Writer.Allocating) anyerror!void = null,
    begins_turn: ?*const fn (context: *anyopaque, entry: TranscriptEntry) bool = null,
};

pub const AssistantTurnSegments = struct {
    /// Raw streamed text from the pacer, with inline SGR runs. No
    /// injected wraps. Paint-time reflow decides wrap boundaries
    /// for the current cols and reasserts SGR at each boundary so
    /// bold and colour never leak into continuation rows.
    text: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *AssistantTurnSegments, alloc: Allocator) void {
        self.text.deinit(alloc);
    }
};

pub const RawEntryClass = enum {
    welcome,
    turn_summary,
    tool_status,
    command_output,
    diff_block,
    question_resolution,
    turn_cancellation,
    subagent_status,
    unknown_raw,
};

pub const TranscriptBlockKind = enum {
    user_turn,
    assistant_turn,
    assistant_table,
    assistant_code_block,
    assistant_thematic_rule,
    turn_checklist,
    turn_summary,
    welcome,
    tool_status,
    command_output,
    diff_block,
    system_notice,
    error_notice,
    cancel_notice,
    subagent_status,
    unknown_raw,
    visual_card,
};

pub const TranscriptEntryClass = enum {
    user_turn,
    assistant_turn,
    assistant_table,
    assistant_code_block,
    assistant_thematic_rule,
    turn_outline,
    welcome,
    turn_summary,
    tool_status,
    command_output,
    diff_block,
    system_notice,
    context_notice,
    error_notice,
    cancel_notice,
    subagent_status,
    unknown_raw,
    visual_card,
};

pub const LineProvenance = union(enum) {
    entry: struct {
        entry_id: u32,
        entry_class: TranscriptEntryClass,
        projection_part: enum { body, group_header, group_cancel } = .body,
    },
    block_separator,
    boundary_blank,
    capped_continuation,
    folded_command_output: struct {
        entry_id: ?u32,
        stream: command_output_content.Stream,
    },
    unattributed,
    empty_transcript,
};

pub const RowProvenance = struct {
    row: u16,
    source: LineProvenance,
};

pub fn blockKindForRawClass(class: RawEntryClass) TranscriptBlockKind {
    return switch (class) {
        .welcome => .welcome,
        .turn_summary => .turn_summary,
        .tool_status => .tool_status,
        .command_output => .command_output,
        .diff_block => .diff_block,
        .question_resolution => .cancel_notice,
        .turn_cancellation => .cancel_notice,
        .subagent_status => .subagent_status,
        .unknown_raw => .unknown_raw,
    };
}

pub fn blockKindForNoticeTone(tone: types.NoticeTone) TranscriptBlockKind {
    return switch (tone) {
        .information, .success, .warning, .neutral => .system_notice,
        .@"error" => .error_notice,
        .cancelled => .cancel_notice,
    };
}

pub fn blockGapRowsBetween(prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
    return default_block_gap_policy.gapBetween(prev, next);
}

pub fn blockKindForEntry(entry: TranscriptEntry) TranscriptBlockKind {
    return switch (entry) {
        .raw_bytes => |e| blockKindForRawClass(e.class),
        .semantic_notice => |e| blockKindForNoticeTone(e.tone),
        .user_turn => .user_turn,
        .assistant_turn => .assistant_turn,
        .assistant_table => .assistant_table,
        .assistant_code_block => .assistant_code_block,
        .assistant_thematic_rule => .assistant_thematic_rule,
        .turn_outline => .turn_checklist,
        .visual_card => .visual_card,
    };
}

pub fn isEntryVisibleInCompactPresentation(entry: TranscriptEntry) bool {
    return switch (entry) {
        .semantic_notice => |notice| !notice.inline_hidden and notice.visibility == .compact_and_full,
        inline else => |payload| !payload.inline_hidden,
    };
}

pub fn entryClassForEntry(entry: TranscriptEntry) TranscriptEntryClass {
    return switch (entry) {
        .user_turn => .user_turn,
        .assistant_turn => .assistant_turn,
        .assistant_table => .assistant_table,
        .assistant_code_block => .assistant_code_block,
        .assistant_thematic_rule => .assistant_thematic_rule,
        .turn_outline => .turn_outline,
        .visual_card => .visual_card,
        .semantic_notice => |notice| switch (notice.tone) {
            .information, .success, .warning, .neutral => if (std.ascii.eqlIgnoreCase(notice.topic, "context"))
                .context_notice
            else
                .system_notice,
            .@"error" => .error_notice,
            .cancelled => .cancel_notice,
        },
        .raw_bytes => |raw| switch (raw.class) {
            .welcome => .welcome,
            .turn_summary => .turn_summary,
            .tool_status => .tool_status,
            .command_output => .command_output,
            .diff_block => .diff_block,
            .question_resolution => .cancel_notice,
            .turn_cancellation => .cancel_notice,
            .subagent_status => .subagent_status,
            .unknown_raw => .unknown_raw,
        },
    };
}

pub const BlockGapPolicy = struct {
    default_gap_rows: u16 = 1,

    pub fn gapBetween(self: BlockGapPolicy, prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
        // Consecutive tool rows and their attached output read as one unit.
        if (prev == .tool_status and (next == .tool_status or next == .command_output)) return 0;
        if (prev == .command_output and next == .command_output) return 0;
        if (prev == .subagent_status and next == .subagent_status) return 0;
        return self.default_gap_rows;
    }
};

pub const EntryRenderOverride = struct {
    entry_id: u32,
    kind: TranscriptBlockKind,
    bytes: []const u8,
    line_provenance: []const LineProvenance = &.{},
};

pub const EntryRenderAction = union(enum) {
    keep,
    hide,
    override: struct {
        kind: TranscriptBlockKind,
        bytes: []const u8,
        line_provenance: []const LineProvenance = &.{},
    },
};

pub const default_block_gap_policy: BlockGapPolicy = .{};

/// Value-only attribution retained with every entry, including steering rows.
/// Scalar completion fields repeat so any retained/page-first entry can render
/// the turn header without retaining or copying the original checklist.
pub const EntryTurnMetadata = struct {
    ordinal: u64,
    turn_id: ?u64 = null,
    first_entry_id: u32,
    started_at_ms: ?i64 = null,
    duration_ms: ?u64 = null,
    checklist: ?TurnChecklistOutcome = null,
};

pub const TurnChecklistOutcome = struct {
    done: usize = 0,
    total: usize = 0,
    failed: usize = 0,
    pending: usize = 0,
};

pub const TranscriptEntry = union(enum) {
    /// Banners, command-output summaries, system notices, spinners:
    /// content with a fixed byte shape that does not reshape across
    /// widths. Entry owns the byte slice; freed with the entry.
    raw_bytes: RawBytesEntry,
    /// One retained semantic notice. Topic and localized body are owned by
    /// the entry; paint-time rendering supplies locale, theme, width, marker,
    /// and spacing.
    semantic_notice: SemanticNoticeEntry,
    /// One user prompt. Stored as its logical text plus images and optional
    /// display-only skill spans; the railed prompt rows are rebuilt at paint
    /// time at the current cols so reshape is correct at any width.
    user_turn: UserTurnEntry,
    /// One assistant response, populated incrementally as the pacer
    /// emits tokens. Reflowed at paint time for the current cols.
    assistant_turn: AssistantTurnEntry,
    /// One completed Markdown table, retained as cells so it can be
    /// re-laid out at the active terminal width.
    assistant_table: AssistantTableEntry,
    /// One completed Markdown code block, retained as literal source so it
    /// can be re-laid out at the active terminal width.
    assistant_code_block: AssistantCodeBlockEntry,
    /// One completed Markdown thematic rule, retained semantically so it
    /// can fill the active terminal width.
    assistant_thematic_rule: AssistantThematicRuleEntry,
    /// The turn's step checklist, written after its final answer. Rebuilt
    /// at the active width on every paint.
    turn_outline: TurnOutlineEntry,
    /// One `kind: "visual"` host block, retained as its wire JSON so the
    /// card reflows at the active width on every paint.
    visual_card: VisualCardEntry,

    pub const RawBytesEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        bytes: []const u8,
        class: RawEntryClass = .unknown_raw,
        lifecycle_pinned: bool = false,
        /// The bytes are host-authored lifecycle prose that replaced the
        /// tool's own status (a turn handed to the background), not tool or
        /// command content: projections keep the row verbatim and never
        /// parse it as a command phrase.
        host_lifecycle_status: bool = false,
        /// Durable background turn this row describes, when the host routed
        /// a turn to the background. Null for ordinary rows.
        background_turn_id: ?u64 = null,
        /// The row is the host's selected background turn; presentation
        /// reads this typed flag instead of inferring selection from bytes.
        background_selected: bool = false,
        /// Typed usage behind a `.turn_summary` row; the full view re-fits
        /// its atomic values to the viewer width instead of hard-wrapping
        /// the inline bytes. Null for every other row.
        turn_summary: ?types.TurnSummary = null,
    };

    pub const SemanticNoticeEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        topic: []const u8,
        tone: types.NoticeTone,
        body: localized_text.LocalizedText,
        visibility: types.NoticeVisibility,
        // The producer will replace this entry in place; its bytes are not
        // final and must not be released into terminal history.
        pending_replacement: bool = false,
    };

    pub const UserTurnEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        turn: types.UserTurn,
        skill_tokens: []input_visual_layout.SkillTokenSpan = &.{},
    };

    pub const AssistantTurnEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        /// Opens directly after earlier prose, a table, a code block, or a
        /// rule of the same message, so it continues that message under its
        /// single `●` instead of opening with one. Fixed when the entry is
        /// created; turn completion never changes it.
        continues_message: bool = false,
        segments: AssistantTurnSegments,
    };

    pub const AssistantTableEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        table: assistant_presentation.TablePayload,
    };

    pub const AssistantCodeBlockEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        block: assistant_presentation.CodeBlockPayload,
    };

    pub const AssistantThematicRuleEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
    };

    pub const TurnOutlineEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        /// Owned by the entry.
        checklist: types.TurnChecklist,
        duration_ms: ?u64 = null,
    };

    pub const VisualCardEntry = struct {
        id: u32,
        created_at_ms: i64 = 0,
        turn_metadata: ?EntryTurnMetadata = null,
        inline_hidden: bool = false,
        /// Owned by the entry.
        block_json: []const u8,
    };

    pub fn hideInline(self: *TranscriptEntry) void {
        switch (self.*) {
            inline else => |*payload| payload.inline_hidden = true,
        }
    }

    pub fn id(self: TranscriptEntry) u32 {
        return switch (self) {
            .raw_bytes => |e| e.id,
            .semantic_notice => |e| e.id,
            .user_turn => |e| e.id,
            .assistant_turn => |e| e.id,
            .assistant_table => |e| e.id,
            .assistant_code_block => |e| e.id,
            .assistant_thematic_rule => |e| e.id,
            .turn_outline => |e| e.id,
            .visual_card => |e| e.id,
        };
    }

    pub fn createdAtMs(self: TranscriptEntry) i64 {
        return switch (self) {
            .raw_bytes => |e| e.created_at_ms,
            .semantic_notice => |e| e.created_at_ms,
            .user_turn => |e| e.created_at_ms,
            .assistant_turn => |e| e.created_at_ms,
            .assistant_table => |e| e.created_at_ms,
            .assistant_code_block => |e| e.created_at_ms,
            .assistant_thematic_rule => |e| e.created_at_ms,
            .turn_outline => |e| e.created_at_ms,
            .visual_card => |e| e.created_at_ms,
        };
    }

    pub fn timestampMs(self: TranscriptEntry) ?i64 {
        const timestamp = self.createdAtMs();
        return if (timestamp > 0) timestamp else null;
    }

    pub fn turnMetadata(self: TranscriptEntry) ?EntryTurnMetadata {
        return switch (self) {
            inline else => |payload| payload.turn_metadata,
        };
    }

    pub fn setTurnMetadata(self: *TranscriptEntry, metadata: ?EntryTurnMetadata) void {
        switch (self.*) {
            inline else => |*payload| payload.turn_metadata = metadata,
        }
    }

    pub fn deinit(self: *TranscriptEntry, alloc: Allocator) void {
        switch (self.*) {
            .raw_bytes => |e| {
                mem_utils.free(alloc, e.bytes);
            },
            .semantic_notice => |e| {
                mem_utils.free(alloc, e.topic);
                e.body.deinit(alloc);
            },
            .user_turn => |*e| {
                types.freeUserTurn(alloc, e.turn);
                for (e.skill_tokens) |token| {
                    mem_utils.free(alloc, @constCast(token.name));
                    mem_utils.free(alloc, @constCast(token.path));
                }
                if (e.skill_tokens.len > 0) mem_utils.free(alloc, e.skill_tokens);
            },
            .assistant_turn => |*e| e.segments.deinit(alloc),
            .assistant_table => |*e| e.table.deinit(alloc),
            .assistant_code_block => |*e| e.block.deinit(alloc),
            .assistant_thematic_rule => {},
            .turn_outline => |e| types.freeTurnChecklist(alloc, e.checklist),
            .visual_card => |e| mem_utils.free(alloc, e.block_json),
        }
    }
};

/// True when the body renders no bytes in any locale. Catalog messages always
/// carry text, so only literal bytes decide.
pub fn noticeBodyIsEmpty(body: localized_text.LocalizedText) bool {
    return switch (body) {
        .literal => |bytes| bytes.len == 0,
        .catalog => false,
        .concat, .presentation => |parts| for (parts) |part| {
            if (!noticeBodyIsEmpty(part)) break false;
        } else true,
        .rows => |rows| rows.len == 0,
    };
}

/// Aligned `label  value` rows: a structured rows body (alone or leading a
/// concatenation), or text that opens on a fresh line.
fn noticeBodyIsRowBlock(body: localized_text.LocalizedText, rendered: []const u8) bool {
    return switch (body) {
        .rows => true,
        .concat => |parts| parts.len > 0 and parts[0] == .rows,
        else => rendered.len > 0 and rendered[0] == '\n',
    };
}

/// Bytes a retained body holds, for retention budgets. Numeric arguments
/// count their fixed size.
pub fn noticeBodyRetainedBytes(body: localized_text.LocalizedText) usize {
    return switch (body) {
        .literal => |bytes| bytes.len,
        .catalog => |message| blk: {
            var total = message.id.len;
            for (message.args) |arg| total +|= switch (arg) {
                .string => |bytes| bytes.len,
                .text => |value| noticeBodyRetainedBytes(value),
                else => @sizeOf(localized_text.Arg),
            };
            break :blk total;
        },
        .concat, .presentation => |parts| blk: {
            var total: usize = 0;
            for (parts) |part| total +|= noticeBodyRetainedBytes(part);
            break :blk total;
        },
        .rows => |rows| blk: {
            var total: usize = 0;
            for (rows) |row| total +|= noticeBodyRetainedBytes(row.label) +| noticeBodyRetainedBytes(row.value);
            break :blk total;
        },
    };
}

fn renderThematicRuleForTranscript(alloc: Allocator, cols: u16) ![]u8 {
    if (cols == 0) return mem_utils.dupe(alloc, "");

    const gutter = assistant_wrap.gutterWidth(cols);
    const available = cols -| gutter;
    const inset = @min(ansi.horizontal_rule_inset, available -| 1);
    const rule_width = @min(ansi.horizontal_rule_width, available -| inset);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendNTimes(alloc, ' ', gutter + inset);
    const rule = ansi.table_horiz ** ansi.horizontal_rule_width;
    try ansi.writeRule(alloc, &out, rule[0 .. rule_width * ansi.table_horiz.len]);
    return out.toOwnedSlice(alloc);
}

pub fn toolStatusOmissionMarker(cols: u16) []const u8 {
    return switch (cols) {
        0 => "",
        1 => ".",
        2 => "..",
        else => "...",
    };
}

const ToolStatusLine = struct {
    end: usize,
    next: usize,
    hard_break: bool = false,
    omitted_rune: bool = false,
};

fn skipToolStatusWrapWhitespace(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return index;
}

fn toolStatusTokenExceedsWidth(text: []const u8, start: usize, max_width: usize) bool {
    if (max_width == 0) return false;

    var index = start;
    var width: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            index = end;
            continue;
        }
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return false;
        if (byte < 32) {
            index += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(text, index);
        const cell_width = unit.cell_width;
        if (width + cell_width > max_width) return true;
        width += cell_width;
        index += unit.byte_len;
    }
    return false;
}

fn scanToolStatusLine(text: []const u8, start: usize, max_width: usize) ToolStatusLine {
    if (start >= text.len or max_width == 0) return .{ .end = start, .next = start };

    var index = start;
    var width: usize = 0;
    var last_wrap_end: ?usize = null;
    var last_wrap_next: usize = start;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            index = end;
            continue;
        }
        if (byte == '\n' or byte == '\r') {
            const next = if (byte == '\r' and index + 1 < text.len and text[index + 1] == '\n')
                index + 2
            else
                index + 1;
            return .{ .end = index, .next = next, .hard_break = true };
        }
        if (byte == ' ' or byte == '\t') {
            const next = skipToolStatusWrapWhitespace(text, index);
            const cell_width: usize = if (byte == ' ') 1 else 0;
            if (width + cell_width > max_width) {
                return .{ .end = index, .next = next };
            }
            last_wrap_end = index;
            last_wrap_next = next;
            width += cell_width;
            index += 1;
            continue;
        }
        if (byte < 32) {
            index += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(text, index);
        const cell_width = unit.cell_width;
        if (width + cell_width > max_width) {
            if (last_wrap_end) |end| {
                if (toolStatusTokenExceedsWidth(text, last_wrap_next, max_width)) {
                    return .{ .end = index, .next = index };
                }
                return .{ .end = end, .next = last_wrap_next };
            }
            if (width == 0) {
                return .{
                    .end = index,
                    .next = index + unit.byte_len,
                    .omitted_rune = true,
                };
            }
            return .{ .end = index, .next = index };
        }
        width += cell_width;
        index += unit.byte_len;
    }

    return .{ .end = index, .next = index };
}

fn lineLeavesToolStatusContent(text: []const u8, line: ToolStatusLine) bool {
    return line.next < text.len or line.omitted_rune;
}

fn plainToolStatusFitsPreview(text: []const u8, cols: u16) bool {
    if (text.len > cols) return false;

    var hard_breaks: u8 = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        switch (text[index]) {
            0x1b => return false,
            '\n' => {
                hard_breaks += 1;
                if (hard_breaks > 1) return false;
            },
            '\r' => {
                hard_breaks += 1;
                if (hard_breaks > 1) return false;
                if (index + 1 < text.len and text[index + 1] == '\n') index += 1;
            },
            else => {},
        }
    }
    return true;
}

fn toolStatusNeedsPreview(text: []const u8, cols: u16) bool {
    if (cols == 0 or text.len == 0) return false;
    if (plainToolStatusFitsPreview(text, cols)) return false;

    const first = scanToolStatusLine(text, 0, cols);
    if (first.omitted_rune) return true;
    if (first.hard_break) return first.next < text.len;
    return lineLeavesToolStatusContent(text, first);
}

fn appendToolStatusSgrReplay(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var index: usize = 0;
    var replayed_sgr = false;
    while (index < text.len) {
        if (text[index] != 0x1b) {
            index += 1;
            continue;
        }

        const end = display_width.ansiSequenceEnd(text, index);
        const sequence = text[index..end];
        if (sequence.len >= 3 and sequence[1] == '[' and sequence[sequence.len - 1] == 'm') {
            if (!replayed_sgr) {
                try out.appendSlice(alloc, "\x1b[0m");
                replayed_sgr = true;
            }
            try out.appendSlice(alloc, sequence);
        }
        index = end;
    }
}

const DiffPrefix = struct {
    text_start: usize,
    width: u16,
};

fn skipDiffPrefixAnsi(line: []const u8, index: *usize) void {
    while (index.* < line.len and line[index.*] == 0x1b) {
        index.* = display_width.ansiSequenceEnd(line, index.*);
    }
}

fn consumeDiffPrefixByte(line: []const u8, index: *usize, expected: u8) bool {
    skipDiffPrefixAnsi(line, index);
    if (index.* >= line.len or line[index.*] != expected) return false;
    index.* += 1;
    return true;
}

fn diffPrefix(line: []const u8) ?DiffPrefix {
    var index: usize = 0;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    skipDiffPrefixAnsi(line, &index);
    if (!std.mem.startsWith(u8, line[index..], "│")) return null;
    index += "│".len;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;

    while (true) {
        skipDiffPrefixAnsi(line, &index);
        if (index >= line.len or line[index] != ' ') break;
        index += 1;
    }
    var digit_count: usize = 0;
    while (true) {
        skipDiffPrefixAnsi(line, &index);
        if (index >= line.len or !std.ascii.isDigit(line[index])) break;
        digit_count += 1;
        index += 1;
    }
    if (digit_count == 0) return null;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    skipDiffPrefixAnsi(line, &index);
    if (index >= line.len) return null;
    switch (line[index]) {
        '+', '-', ' ' => {},
        else => return null,
    }
    index += 1;
    if (!consumeDiffPrefixByte(line, &index, ' ')) return null;
    skipDiffPrefixAnsi(line, &index);

    const text_start = index;
    const width = std.math.cast(u16, display_width.visibleWidthIgnoringAnsi(line[0..text_start])) orelse return null;
    return .{ .text_start = text_start, .width = width };
}

fn isCompleteSgr(sequence: []const u8) bool {
    return sequence.len >= 3 and sequence[0] == 0x1b and sequence[1] == '[' and sequence[sequence.len - 1] == 'm';
}

fn appendSgrTransitions(
    alloc: Allocator,
    transitions: *std.ArrayList(u8),
    bytes: []const u8,
) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] != 0x1b) {
            index += display_width.decodeNextRune(bytes, index).len;
            continue;
        }
        const end = display_width.ansiSequenceEnd(bytes, index);
        const sequence = bytes[index..end];
        if (isCompleteSgr(sequence)) try transitions.appendSlice(alloc, sequence);
        index = end;
    }
}

fn reflowDiffRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    prefix: DiffPrefix,
    cols: u16,
) !void {
    try out.appendSlice(alloc, line[0..prefix.text_start]);

    var sgr_transitions: std.ArrayList(u8) = .empty;
    defer sgr_transitions.deinit(alloc);
    try appendSgrTransitions(alloc, &sgr_transitions, line[0..prefix.text_start]);

    var col: u16 = prefix.width + 1;
    var index = prefix.text_start;
    while (index < line.len) {
        if (line[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(line, index);
            const sequence = line[index..end];
            try out.appendSlice(alloc, sequence);
            if (isCompleteSgr(sequence)) try sgr_transitions.appendSlice(alloc, sequence);
            index = end;
            continue;
        }

        const unit = display_width.displayUnitAt(line, index);
        const width = unit.cell_width;
        if (width == 0) {
            try out.appendSlice(alloc, line[index .. index + unit.byte_len]);
            index += unit.byte_len;
            continue;
        }
        const cell_width: u16 = @intCast(width);
        if (display_width.shouldWrapAt(col, cell_width, cols)) {
            try out.appendSlice(alloc, "\x1b[0m\n");
            try out.appendSlice(alloc, sgr_transitions.items);
            try out.appendSlice(alloc, "  │ ");
            try out.appendNTimes(alloc, ' ', prefix.width - 4);
            col = prefix.width + 1;
        }
        try out.appendSlice(alloc, line[index .. index + unit.byte_len]);
        col += cell_width;
        index += unit.byte_len;
    }
}

/// Reflows logical diff rows for the current terminal width. The caller owns
/// the returned bytes.
pub fn reflowDiffBlock(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    if (cols == 0 or text.len == 0) return mem_utils.dupe(alloc, text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var start: usize = 0;
    while (start < text.len) {
        const newline = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const end = newline orelse text.len;
        const line = text[start..end];
        if (diffPrefix(line)) |prefix| {
            if (prefix.width < cols) {
                try reflowDiffRow(alloc, &out, line, prefix, cols);
            } else {
                try out.appendSlice(alloc, line);
            }
        } else {
            try out.appendSlice(alloc, line);
        }
        if (newline) |_| {
            try out.append(alloc, '\n');
            start = end + 1;
        } else break;
    }
    return out.toOwnedSlice(alloc);
}

fn formatToolStatusPreview(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or text.len == 0) return out.toOwnedSlice(alloc);

    const first = scanToolStatusLine(text, 0, cols);
    try out.appendSlice(alloc, text[0..first.end]);
    if (!lineLeavesToolStatusContent(text, first)) {
        if (first.hard_break) try out.append(alloc, '\n');
        return out.toOwnedSlice(alloc);
    }

    try out.append(alloc, '\n');
    try appendToolStatusSgrReplay(alloc, &out, text[0..first.end]);
    const continuation_indent: usize = if (cols >= 6) 2 else 0;
    try out.appendNTimes(alloc, ' ', continuation_indent);
    const continuation_width = @as(usize, cols) - continuation_indent;
    const full_second = scanToolStatusLine(text, first.next, continuation_width);
    if (!first.omitted_rune and !lineLeavesToolStatusContent(text, full_second)) {
        try out.appendSlice(alloc, text[first.next..full_second.end]);
        if (full_second.hard_break) try out.append(alloc, '\n');
        return out.toOwnedSlice(alloc);
    }

    const marker = toolStatusOmissionMarker(cols);
    const clipped_second = scanToolStatusLine(text, first.next, continuation_width - marker.len);
    try out.appendSlice(alloc, text[first.next..clipped_second.end]);
    try out.appendSlice(alloc, marker);
    if (std.mem.findScalar(u8, text, 0x1b) != null) try out.appendSlice(alloc, "\x1b[0m");
    return out.toOwnedSlice(alloc);
}

/// Renders a typed command status as one clipped physical row. The caller owns
/// the returned bytes.
pub fn formatCompactCommandStatus(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (cols == 0 or text.len == 0) return alloc.alloc(u8, 0);

    const line_end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    var next = line_end;
    if (next < text.len) {
        if (text[next] == '\r' and next + 1 < text.len and text[next + 1] == '\n') {
            next += 2;
        } else {
            next += 1;
        }
    }
    const line = text[0..line_end];
    const preserve_trailing_newline =
        (text[text.len - 1] == '\n' or text[text.len - 1] == '\r');
    if (next == text.len and display_width.visibleWidthIgnoringAnsi(line) <= cols) {
        return if (preserve_trailing_newline)
            std.fmt.allocPrint(alloc, "{s}\n", .{line})
        else
            mem_utils.dupe(alloc, line);
    }

    const prefix = display_width.prefixByWidthIgnoringAnsi(line, cols - 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, prefix);
    try out.appendSlice(alloc, "…");
    if (std.mem.findScalar(u8, prefix, 0x1b) != null) {
        try out.appendSlice(alloc, "\x1b[0m");
    }
    if (preserve_trailing_newline) try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

fn formatFullToolStatus(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or text.len == 0) return out.toOwnedSlice(alloc);

    var start: usize = 0;
    var continuation = false;
    while (start < text.len) {
        const indent: usize = if (continuation and cols >= 6) 2 else 0;
        const line = scanToolStatusLine(text, start, @as(usize, cols) - indent);
        if (continuation) {
            try out.append(alloc, '\n');
            try appendToolStatusSgrReplay(alloc, &out, text[0..start]);
            try out.appendNTimes(alloc, ' ', indent);
        }
        try out.appendSlice(alloc, text[start..line.end]);

        start = line.next;
        continuation = true;

        if (line.hard_break and start == text.len) try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// Tables read by column through alignment, not boxes: a grid with one
/// header underline when its columns fit, else one record per data row.
fn renderTableForTranscript(
    alloc: Allocator,
    table: assistant_presentation.TablePayload,
    cols: u16,
) ![]u8 {
    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(alloc);
    if (cols == 0 or table.rows.len == 0 or table.column_count == 0) return rendered.toOwnedSlice(alloc);
    const widths = try alloc.alloc(usize, table.column_count);
    defer mem_utils.free(alloc, widths);
    @memset(widths, 0);
    for (table.rows) |row| for (row.cells, 0..) |cell, col| {
        widths[col] = @max(widths[col], display_width.visibleWidthIgnoringAnsi(cell));
    };
    if (fitTableWidths(table, widths, cols)) {
        try renderTableGrid(alloc, table, widths, &rendered);
    } else {
        // Record values wrap like prose, so they keep the prose measure.
        try renderTableRecords(alloc, table, @intCast(@min(@as(usize, cols), assistant_wrap.readable_measure_cells)), &rendered);
    }
    return rendered.toOwnedSlice(alloc);
}

fn renderCodeBlockForTranscriptWithTheme(
    alloc: Allocator,
    block: assistant_presentation.CodeBlockPayload,
    cols: u16,
    theme: CodeHighlightTheme,
) ![]u8 {
    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(alloc);
    if (cols == 0) return rendered.toOwnedSlice(alloc);

    if (std.ascii.eqlIgnoreCase(block.language, "mermaid")) {
        const diagram_theme: mermaid_render.Theme = if (!shared_theme.colorEnabled() or io_mod.getenv("NO_COLOR") != null)
            .neutral
        else switch (theme) {
            .dark => .dark,
            .light => .light,
        };
        if (try mermaid_render.render(alloc, block.code, cols, diagram_theme)) |diagram| return diagram;
    }

    const profile = if (block.language.len > 0)
        code_highlight_languages.resolve(block.language)
    else
        code_highlight_languages.infer(alloc, block.code);
    const language = if (block.language.len > 0)
        block.language
    else if (profile) |inferred|
        inferred.label
    else
        "";
    const styled_code = if (!shared_theme.colorEnabled())
        null
    else if (profile) |resolved|
        if (resolved.diff_lines)
            try code_highlight.highlightDiff(alloc, block.code, theme, ui_render.diff_added_marker_style, ui_render.diff_removed_marker_style)
        else
            try code_highlight.highlight(alloc, block.code, resolved, theme, null)
    else
        null;
    defer if (styled_code) |code| mem_utils.free(alloc, code);
    const code = styled_code orelse block.code;

    const with_rail = cols >= 6;
    if (with_rail and language.len > 0) {
        const caption_width = @min(@as(usize, cols), assistant_wrap.readable_measure_cells) - code_rail_cells;
        const caption = display_width.prefixByWidth(language, caption_width);
        const muted = shared_theme.roleStyle(.muted);
        try rendered.appendNTimes(alloc, ' ', code_rail_cells);
        try rendered.appendSlice(alloc, muted);
        if (caption.len == language.len) {
            try rendered.appendSlice(alloc, caption);
        } else {
            try rendered.appendSlice(alloc, display_width.prefixByWidth(caption, caption_width - 1));
            try rendered.appendSlice(alloc, "…");
        }
        if (muted.len > 0) try rendered.appendSlice(alloc, shared_theme.closingFor(muted));
        try rendered.append(alloc, '\n');
    }

    var start: usize = 0;
    while (true) {
        const end = std.mem.findScalarPos(u8, code, start, '\n') orelse code.len;
        try appendCodeLine(alloc, &rendered, code[start..end], cols, with_rail);
        if (end +| 1 >= code.len) break;
        start = end + 1;
    }
    return rendered.toOwnedSlice(alloc);
}

const CodeStyle = struct {
    foreground: ?[]const u8 = null,

    fn apply(self: *CodeStyle, text: []const u8) void {
        var index: usize = 0;
        while (std.mem.findScalarPos(u8, text, index, 0x1b)) |start| {
            index = display_width.ansiSequenceEnd(text, start);
            self.applySequence(text[start..index]);
        }
    }

    fn applySequence(self: *CodeStyle, sequence: []const u8) void {
        if (sequence.len < 3 or sequence[0] != 0x1b or sequence[1] != '[' or sequence[sequence.len - 1] != 'm') return;
        if (sequence.len == 3 or std.mem.eql(u8, sequence, "\x1b[39m") or std.mem.eql(u8, sequence, "\x1b[0m")) {
            self.foreground = null;
            return;
        }
        var params = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
        while (params.next()) |param| {
            const value = std.fmt.parseInt(u8, param, 10) catch continue;
            if (value == 38 or (value >= 30 and value <= 37) or (value >= 90 and value <= 97)) {
                self.foreground = sequence;
                return;
            }
            if (value == 48) {
                const mode = params.next() orelse break;
                for (0..if (std.mem.eql(u8, mode, "2")) @as(usize, 3) else 1) |_| _ = params.next();
            }
        }
    }
};

const VisibleUnit = struct {
    start: usize,
    len: usize,
    width: usize,
};

fn firstCodeGlyph(text: []const u8) ?VisibleUnit {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            index = end;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        if (unit.cell_width > 0) return .{ .start = index, .len = unit.byte_len, .width = unit.cell_width };
        index += unit.byte_len;
    }
    return null;
}

fn appendCodeLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    cols: usize,
    with_rail: bool,
) !void {
    const content_width = cols - (if (with_rail) code_rail_cells else 0);
    const indent = leadingCodeIndent(line);
    const indent_width = display_width.visibleWidth(indent);
    // A wrapped continuation hangs two cells past the line's own indent so it
    // never reads as the next source line.
    const hang: usize = if (indent_width + code_continuation_hang + minimum_code_continuation_cells <= content_width) code_continuation_hang else 0;
    var remaining = line;
    var continuation = false;
    var style: CodeStyle = .{};
    if (remaining.len == 0) return appendCodeRow(alloc, out, with_rail, "", 0, .{}, "", .{});
    while (remaining.len > 0) {
        const continuation_indent = continuation and indent_width + 1 < content_width;
        const extra: usize = if (continuation_indent) hang else 0;
        const available_width = content_width - (if (continuation_indent) indent_width else 0) - extra;
        const leading = if (continuation_indent) indent else "";
        var prefix = codeRowPrefix(remaining, available_width);
        if (firstCodeGlyph(prefix) == null) {
            const rune = firstCodeGlyph(remaining) orelse {
                style.apply(remaining);
                break;
            };
            if (rune.width > available_width) {
                var fallback_style = style;
                fallback_style.apply(remaining[0..rune.start]);
                try appendCodeRow(alloc, out, with_rail, leading, extra, fallback_style, "?", fallback_style);
                style = fallback_style;
                remaining = remaining[rune.start + rune.len ..];
                continuation = true;
                continue;
            }
            prefix = remaining[0 .. rune.start + rune.len];
        }
        const row_style = style;
        style.apply(prefix);
        try appendCodeRow(alloc, out, with_rail, leading, extra, row_style, prefix, style);
        remaining = remaining[prefix.len..];
        continuation = true;
    }
}

const code_rail_cells: usize = 2;
const code_continuation_hang: usize = 2;
const minimum_code_continuation_cells: usize = 16;

/// Bytes after which a long code line may wrap without splitting a token.
fn breaksAfter(byte: u8) bool {
    return switch (byte) {
        ' ', ',', ';', '(', '[', '{', '=', '&', '|', '+', '-', '*', '/', '>', '<' => true,
        else => false,
    };
}

/// The longest prefix of `text` that fits `max_cells`, cut at a token
/// boundary in its second half when the line continues past it: after a
/// space, comma, operator or opening bracket, else before a member `.`.
/// Every byte stays in order, so the rows still copy back to the exact
/// source line.
fn codeRowPrefix(text: []const u8, max_cells: usize) []const u8 {
    const hard = display_width.prefixByWidthIgnoringAnsi(text, max_cells);
    if (hard.len == text.len) return hard;
    var next = hard.len;
    while (next < text.len and text[next] == 0x1b) next = display_width.ansiSequenceEnd(text, next);
    if (next < text.len and text[next] == ' ') return hard;

    var index: usize = 0;
    var cells: usize = 0;
    var after_token: ?usize = null;
    var before_member: ?usize = null;
    while (index < hard.len) {
        if (hard[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(hard, index);
            continue;
        }
        const unit = display_width.displayUnitAt(hard, index);
        const in_second_half = cells * 2 >= max_cells;
        if (in_second_half and hard[index] == '.') before_member = index;
        index += unit.byte_len;
        cells += unit.cell_width;
        if (in_second_half and unit.byte_len == 1 and breaksAfter(hard[index - 1])) after_token = index;
    }
    if (next < text.len and text[next] == '.') before_member = hard.len;
    return hard[0 .. after_token orelse before_member orelse hard.len];
}

fn leadingCodeIndent(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) : (index += 1) {}
    return line[0..index];
}

fn appendCodeRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    with_rail: bool,
    leading: []const u8,
    extra: usize,
    before: CodeStyle,
    content: []const u8,
    after: CodeStyle,
) !void {
    if (with_rail) {
        try ansi.writeRule(alloc, out, "│");
        if (content.len > 0) try out.append(alloc, ' ');
    }
    try out.appendSlice(alloc, leading);
    try out.appendNTimes(alloc, ' ', extra);
    if (before.foreground) |foreground| try out.appendSlice(alloc, foreground);
    try out.appendSlice(alloc, content);
    if (after.foreground != null) try out.appendSlice(alloc, "\x1b[0m");
    try out.append(alloc, '\n');
}

fn sumWidths(widths: []const usize) usize {
    var total: usize = 0;
    for (widths) |width| total += width;
    return total;
}

// Preserve useful values in a grid rather than reducing every column to a
// handful of characters. Short columns retain their natural width.
const minimum_table_column_cells = 16;

fn minimumTableColumnWidth(table: assistant_presentation.TablePayload, col: usize, natural: usize) usize {
    const header = if (table.rows.len > 0 and col < table.rows[0].cells.len)
        display_width.visibleWidthIgnoringAnsi(table.rows[0].cells[col])
    else
        0;
    return @min(natural, @max(header, minimum_table_column_cells));
}

fn cappedTableWidths(table: assistant_presentation.TablePayload, widths: []const usize, cap: usize) usize {
    var total: usize = 0;
    for (widths, 0..) |natural, col| {
        total += @min(natural, @max(cap, minimumTableColumnWidth(table, col, natural)));
    }
    return total;
}

/// Cells between adjacent table columns: the standard value gap.
const table_column_gap = ansi.table_column_sep.len;

fn tableGapCells(column_count: usize) usize {
    return (column_count -| 1) * table_column_gap;
}

fn fitTableWidths(table: assistant_presentation.TablePayload, widths: []usize, cols: usize) bool {
    const gaps = tableGapCells(widths.len);
    if (widths.len == 0 or gaps >= cols) return false;
    const available = cols - gaps;
    if (sumWidths(widths) <= available) return true;
    if (cappedTableWidths(table, widths, 0) > available) return false;

    // Water-fill to a common ceiling: only the widest columns shrink, while
    // headers and each column's minimum remain protected.
    var low: usize = 0;
    var high: usize = available;
    while (low < high) {
        const middle = low + (high - low + 1) / 2;
        if (cappedTableWidths(table, widths, middle) <= available) {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    var spare = available - cappedTableWidths(table, widths, low);
    for (widths, 0..) |*width, col| {
        const natural = width.*;
        width.* = @min(natural, @max(low, minimumTableColumnWidth(table, col, natural)));
        if (spare > 0 and width.* == low and width.* < natural) {
            width.* += 1;
            spare -= 1;
        }
    }
    return true;
}

fn appendTableCellFragment(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8, start: usize, end: usize, header: bool) !void {
    if (start == end) return;
    const styled = std.mem.findScalar(u8, cell, 0x1b) != null;
    var hyperlink: ?[]const u8 = null;
    if (styled and start > 0) {
        try appendToolStatusSgrReplay(alloc, out, cell[0..start]);
        updateNoticeHyperlinkState(cell[0..start], &hyperlink);
        if (hyperlink) |open| try out.appendSlice(alloc, open);
    }
    if (header) {
        try assistant_presentation.writeTableHeaderCell(alloc, out, cell[start..end]);
    } else {
        try out.appendSlice(alloc, cell[start..end]);
    }
    if (styled) {
        updateNoticeHyperlinkState(cell[start..end], &hyperlink);
        if (hyperlink != null) try out.appendSlice(alloc, notice_osc8_close);
        try out.appendSlice(alloc, "\x1b[0m");
    }
}

/// Columns aligned on measured widths with one header underline. Cells wrap
/// inside their column; when any data row wraps, a blank row separates data
/// rows so a continuation never reads as the next row. Trailing padding is
/// never written.
fn renderTableGrid(alloc: Allocator, table: assistant_presentation.TablePayload, widths: []const usize, out: *std.ArrayList(u8)) !void {
    const offsets = try alloc.alloc(usize, widths.len);
    defer alloc.free(offsets);
    var data_rows_wrap = false;
    for (table.rows[1..]) |row| for (row.cells, 0..) |cell, col| {
        if (display_width.visibleWidthIgnoringAnsi(cell) > widths[col]) data_rows_wrap = true;
    };
    for (table.rows, 0..) |row, row_index| {
        if (row_index > 1 and data_rows_wrap) try out.append(alloc, '\n');
        @memset(offsets, 0);
        var more = true;
        while (more) {
            more = false;
            var pending_spaces: usize = 0;
            for (widths, 0..) |width, col| {
                const cell: []const u8 = if (col < row.cells.len) row.cells[col] else "";
                const start = offsets[col];
                const fitted = line_break.fit(cell[start..], width);
                const pad = width - fitted.cells;
                const left_pad = switch (table.alignments[col]) {
                    .left => 0,
                    .right => pad,
                    .center => pad / 2,
                };
                if (col > 0) pending_spaces += table_column_gap;
                if (fitted.end > 0) {
                    try out.appendNTimes(alloc, ' ', pending_spaces + left_pad);
                    try appendTableCellFragment(alloc, out, cell, start, start + fitted.end, row_index == 0);
                    pending_spaces = pad - left_pad;
                } else {
                    pending_spaces += width;
                }
                offsets[col] += fitted.next;
                more = more or offsets[col] < cell.len;
            }
            try out.append(alloc, '\n');
        }
        if (row_index == 0) try ansi.writeTableHeaderRule(alloc, out, widths);
    }
}

/// Narrowest value column beside record labels before values stack below them.
const minimum_record_value_cells = 12;

/// Writes `text` wrapped to `width` cells, one row per line, each led by
/// `indent` spaces (the first only when `indent_first`). A display unit
/// wider than the row becomes one `?`, never half a glyph.
fn appendWrappedTableText(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    indent: usize,
    width: usize,
    indent_first: bool,
    style: []const u8,
) !void {
    var start: usize = 0;
    var first = true;
    while (true) {
        if (!first or indent_first) try out.appendNTimes(alloc, ' ', indent);
        const fitted = line_break.fit(text[start..], width);
        var consumed = fitted.next;
        try out.appendSlice(alloc, style);
        if (consumed == 0 and start < text.len) {
            if (firstCodeGlyph(text[start..])) |unit| {
                consumed = unit.start + unit.len;
                try out.append(alloc, '?');
            } else {
                consumed = text.len - start;
            }
        } else {
            try appendTableCellFragment(alloc, out, text, start, start + fitted.end, false);
        }
        if (style.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(style));
        try out.append(alloc, '\n');
        start += consumed;
        first = false;
        if (start >= text.len) break;
    }
}

/// One record per data row when the columns cannot fit side by side:
/// tertiary header labels aligned on the widest label, values beside them
/// with a hanging indent, records separated by one blank row. When labels
/// would take more than half the row, each value hangs below its label.
fn renderTableRecords(alloc: Allocator, table: assistant_presentation.TablePayload, cols: u16, out: *std.ArrayList(u8)) !void {
    const width: usize = cols;
    const header_cells = table.rows[0].cells;
    var label_width: usize = 0;
    for (header_cells) |cell| label_width = @max(label_width, display_width.visibleWidthIgnoringAnsi(cell));
    const value_col = label_width + table_column_gap;
    const side_by_side = value_col * 2 <= width and width - value_col >= minimum_record_value_cells;
    const stacked_indent: usize = if (width >= 6) 2 else 0;
    const label_style = shared_theme.roleStyle(.tertiary);
    for (table.rows[1..], 0..) |row, row_index| {
        if (row_index > 0) try out.append(alloc, '\n');
        for (0..table.column_count) |col| {
            const header: []const u8 = if (col < header_cells.len) header_cells[col] else "";
            const value: []const u8 = if (col < row.cells.len) row.cells[col] else "";
            if (side_by_side) {
                try out.appendSlice(alloc, label_style);
                try appendTableCellFragment(alloc, out, header, 0, header.len, false);
                if (label_style.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(label_style));
                try out.appendNTimes(alloc, ' ', value_col - display_width.visibleWidthIgnoringAnsi(header));
                try appendWrappedTableText(alloc, out, value, value_col, width - value_col, false, "");
            } else {
                try appendWrappedTableText(alloc, out, header, 0, width, false, label_style);
                try appendWrappedTableText(alloc, out, value, stacked_indent, width - stacked_indent, true, "");
            }
        }
    }
}

const NoticeLine = struct {
    end: usize,
    next: usize,
};

const notice_osc8_prefix = "\x1b]8;";
const notice_osc8_close = "\x1b]8;;\x1b\\";

fn updateNoticeHyperlinkState(fragment: []const u8, active: *?[]const u8) void {
    var offset: usize = 0;
    while (std.mem.findPos(u8, fragment, offset, notice_osc8_prefix)) |start| {
        const sequence_end = display_width.ansiSequenceEnd(fragment, start);
        const sequence = fragment[start..sequence_end];
        const terminator_len: usize = if (sequence[sequence.len - 1] == 0x07)
            1
        else if (sequence.len >= 2 and sequence[sequence.len - 2] == 0x1b and sequence[sequence.len - 1] == '\\')
            2
        else
            return;
        const payload = sequence[notice_osc8_prefix.len .. sequence.len - terminator_len];
        const separator = std.mem.findScalar(u8, payload, ';') orelse return;
        active.* = if (separator + 1 == payload.len)
            null
        else
            sequence;
        offset = sequence_end;
    }
}

fn scanNoticeLine(text: []const u8, start: usize, max_width: usize) NoticeLine {
    const fitted = line_break.fit(text[start..], max_width);
    if (fitted.next > 0) return .{ .end = start + fitted.end, .next = start + fitted.next };
    // Keep the existing tiny-width policy: consume one whole display unit.
    const unit = display_width.displayUnitAt(text, start);
    return .{ .end = start + unit.byte_len, .next = start + unit.byte_len };
}

fn noticeLabelStyle(styles: Styles, tone: types.NoticeTone) []const u8 {
    return switch (tone) {
        .information => styles.notice_information_style,
        .success => styles.notice_success_style,
        .warning => styles.notice_warning_style,
        .@"error" => styles.notice_error_style,
        .cancelled => styles.notice_cancelled_style,
        .neutral => styles.system_notice_text_style,
    };
}

fn noticeContinuationIndent(text: []const u8, cursor: usize, cols: u16) usize {
    if (cols <= 2 or cursor >= text.len) return 0;
    const line_start = cursor > 0 and (text[cursor - 1] == '\n' or text[cursor - 1] == '\r');
    if (line_start and (std.mem.startsWith(u8, text[cursor..], "├ ") or std.mem.startsWith(u8, text[cursor..], "└ "))) return 0;
    if (text[cursor] == '\n' or text[cursor] == '\r') return 2;
    const unit = display_width.displayUnitAt(text, cursor);
    return if (unit.cell_width <= cols - 2) 2 else 0;
}

fn appendNoticeRow(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    logical: []const u8,
    label_end: usize,
    start: usize,
    end: usize,
    indent: usize,
    styles: Styles,
    tone: types.NoticeTone,
    active_hyperlink: *?[]const u8,
) !void {
    try out.appendNTimes(alloc, ' ', indent);
    if (active_hyperlink.*) |opener| try out.appendSlice(alloc, opener);
    if (start < @min(end, label_end)) {
        try out.appendSlice(alloc, noticeLabelStyle(styles, tone));
        try out.appendSlice(alloc, logical[start..@min(end, label_end)]);
        try out.appendSlice(alloc, styles.reset_style);
    }
    if (end > label_end) {
        try out.appendSlice(alloc, styles.system_notice_text_style);
        try out.appendSlice(alloc, logical[@max(start, label_end)..end]);
        try out.appendSlice(alloc, styles.reset_style);
    }
    if (start == end) try out.appendSlice(alloc, styles.reset_style);
    updateNoticeHyperlinkState(logical[start..end], active_hyperlink);
    if (active_hyperlink.* != null) try out.appendSlice(alloc, notice_osc8_close);
}

/// Host turn-continuation notices (topic `continue`) are bookkeeping, not
/// conversation: one dim row in the prose gutter, never a labelled notice.
pub fn isContinuationNotice(topic: []const u8) bool {
    return std.mem.eql(u8, topic, "continue");
}

/// Topic of the host's session-resumed notice. The full view attributes a
/// leading one to the first resumed turn instead of the space above it.
pub const session_resumed_topic = "session resumed";

pub fn isSessionResumedNotice(topic: []const u8) bool {
    return std.mem.eql(u8, topic, session_resumed_topic);
}

/// Ctrl+O usage row from the typed turn summary: `  7s  166 tokens out  …`.
/// The duration is primary; usage values are atomic and drop whole from
/// the end (cache write, cache read, message estimate, output) until the
/// row fits the readable measure, so a value never wraps across rows.
/// No trailing newline; empty when even the duration cannot fit. Caller
/// owns the result.
fn renderFullTurnSummary(alloc: Allocator, summary: types.TurnSummary, cols: u16, styles: Styles) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const width = @min(@as(usize, cols), @as(usize, assistant_wrap.gutterWidth(cols)) + assistant_wrap.readable_measure_cells);
    var duration_buf: [24]u8 = undefined;
    const duration = activity_status.formatTurnDuration(&duration_buf, summary.turn_duration_ms);
    var used = 2 + display_width.visibleWidth(duration);
    if (used > width) return out.toOwnedSlice(alloc);
    const usage = try activity_status.TokenProgressSegments.init(summary.token_progress, styles.locale);
    var kept: usize = 0;
    while (kept < usage.len) : (kept += 1) {
        const next = used + 2 + display_width.visibleWidth(usage.get(kept));
        if (next > width) break;
        used = next;
    }
    try out.appendSlice(alloc, styles.dim_style);
    try out.appendSlice(alloc, "  ");
    try out.appendSlice(alloc, duration);
    for (0..kept) |index| {
        try out.appendSlice(alloc, "  ");
        try out.appendSlice(alloc, usage.get(index));
    }
    try out.appendSlice(alloc, styles.reset_style);
    return out.toOwnedSlice(alloc);
}

const continuation_glyph = "↻";

/// `  ↻ body` clipped to `cols` with `…`; no trailing newline. Caller owns it.
fn renderContinuationNote(alloc: Allocator, body: []const u8, styles: Styles, cols: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const width: usize = @min(@as(usize, cols), assistant_wrap.readable_measure_cells + 2);
    if (width < 4) return out.toOwnedSlice(alloc);
    const first_line = std.mem.trim(u8, body[0 .. std.mem.findAny(u8, body, "\r\n") orelse body.len], " \t");
    try out.appendSlice(alloc, "  ");
    try out.appendSlice(alloc, styles.dim_style);
    try out.appendSlice(alloc, continuation_glyph);
    const room = width - 4;
    if (first_line.len > 0 and room > 0) {
        try out.append(alloc, ' ');
        if (display_width.visibleWidth(first_line) <= room) {
            try out.appendSlice(alloc, first_line);
        } else {
            try out.appendSlice(alloc, display_width.prefixByWidth(first_line, room - 1));
            try out.appendSlice(alloc, "…");
        }
    }
    try out.appendSlice(alloc, styles.reset_style);
    return out.toOwnedSlice(alloc);
}

/// Returns an owned semantic notice block without surrounding blank rows.
pub fn renderSemanticNotice(
    alloc: Allocator,
    notice: types.SemanticNotice,
    styles: Styles,
    cols: u16,
) ![]u8 {
    var notice_styles = styles;
    if (std.mem.eql(u8, notice.topic, "prompt-correction")) {
        notice_styles.notice_information_style = styles.dim_style;
        notice_styles.system_notice_text_style = styles.dim_style;
    }
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(alloc);
    try logical.appendSlice(alloc, types.noticeGlyph(notice.tone));
    try logical.append(alloc, ' ');
    // An empty topic drops the "topic:" label and renders the body alone.
    if (notice.topic.len > 0) {
        try logical.appendSlice(alloc, i18n.ui_transcript.topic(styles.locale, notice.topic));
        try logical.append(alloc, ':');
    }
    const label_end = logical.items.len;
    const rendered_body = try notice.body.render(alloc, styles.locale);
    defer alloc.free(rendered_body);
    const body = std.mem.trimEnd(u8, rendered_body, "\r\n");
    // Aligned `label  value` rows start on a fresh line below the label, and
    // wrapped values hang under their own value column.
    const row_block = noticeBodyIsRowBlock(notice.body, rendered_body);
    if (body.len > 0) {
        if (notice.topic.len > 0) try logical.append(alloc, ' ');
        if (row_block and body[0] != '\n') try logical.append(alloc, '\n');
        try logical.appendSlice(alloc, body);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const measure = @min(@as(usize, cols), assistant_wrap.readable_measure_cells + 2);
    var hang: ?NoticeRowHang = null;
    var cursor: usize = 0;
    var row: usize = 0;
    var active_hyperlink: ?[]const u8 = null;
    while (cursor < logical.items.len) : (row += 1) {
        if (row > 0) try out.append(alloc, '\n');
        const at_line_start = row > 0 and (logical.items[cursor - 1] == '\n' or logical.items[cursor - 1] == '\r');
        if (row_block and at_line_start) hang = noticeRowHang(logical.items, cursor);
        var indent: usize = if (row > 0) noticeContinuationIndent(logical.items, cursor, cols) else 0;
        if (row_block and !at_line_start and row > 0) {
            if (hang) |value| {
                if (indent + value.cells + minimum_record_value_cells <= measure) indent += value.cells;
            }
        }
        const available: usize = @max(measure -| indent, 1);
        var line = scanNoticeLine(logical.items, cursor, available);
        if (row_block and at_line_start) {
            if (hang) |value| {
                // Breaking inside the label gap would strand the label alone;
                // the value starts beside it and breaks at the row edge.
                if (line.end <= cursor + value.bytes and line.next < noticeLineEnd(logical.items, cursor)) {
                    const fitted = display_width.prefixByWidth(logical.items[cursor..noticeLineEnd(logical.items, cursor)], available);
                    if (fitted.len > value.bytes) line = .{ .end = cursor + fitted.len, .next = cursor + fitted.len };
                }
            }
        }
        try appendNoticeRow(
            &out,
            alloc,
            logical.items,
            label_end,
            cursor,
            line.end,
            indent,
            notice_styles,
            notice.tone,
            &active_hyperlink,
        );
        cursor = line.next;
    }
    return out.toOwnedSlice(alloc);
}

const NoticeRowHang = struct {
    /// Bytes from the line start to its value column.
    bytes: usize,
    cells: usize,
};

/// The value column of one `label  value` line: the end of its first run of
/// two or more spaces (a leading run counts). Null when the line has none.
fn noticeRowHang(text: []const u8, start: usize) ?NoticeRowHang {
    const line = text[start..noticeLineEnd(text, start)];
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        if (line[index] != ' ') continue;
        var run_end = index;
        while (run_end < line.len and line[run_end] == ' ') run_end += 1;
        if (run_end - index >= 2 or index == 0) {
            if (run_end == line.len) return null;
            return .{ .bytes = run_end, .cells = display_width.visibleWidth(line[0..run_end]) };
        }
        index = run_end;
    }
    return null;
}

fn noticeLineEnd(text: []const u8, start: usize) usize {
    return std.mem.findAnyPos(u8, text, start, "\r\n") orelse text.len;
}

const TranscriptPresentation = enum {
    compact,
    full,
};

pub fn renderEntryToBlock(
    alloc: Allocator,
    entry: TranscriptEntry,
    cols: u16,
    styles: Styles,
) !RenderedBlock {
    return renderEntryToBlockForPresentationInterruptible(
        alloc,
        entry,
        cols,
        styles,
        .compact,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn renderEntryToBlockForPresentationInterruptible(
    alloc: Allocator,
    entry: TranscriptEntry,
    cols: u16,
    styles: Styles,
    presentation: TranscriptPresentation,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !RenderedBlock {
    const kind = blockKindForEntry(entry);
    if (presentation == .compact and !isEntryVisibleInCompactPresentation(entry)) {
        return .{
            .kind = kind,
            .bytes = "",
            .stored_tail_newlines = 0,
        };
    }
    return switch (entry) {
        .raw_bytes => |e| if (e.class == .tool_status and presentation == .full) blk: {
            const full = try formatFullToolStatus(alloc, e.bytes, cols);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, full);
        } else if (e.class == .turn_summary and presentation == .full and e.turn_summary != null) blk: {
            const fitted = try renderFullTurnSummary(alloc, e.turn_summary.?, cols, styles);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, fitted);
        } else if (e.class == .tool_status and toolStatusNeedsPreview(e.bytes, cols)) blk: {
            const preview = try formatToolStatusPreview(alloc, e.bytes, cols);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, preview);
        } else if (e.class == .diff_block and presentation == .compact) blk: {
            const compact = try reflowDiffBlock(alloc, e.bytes, cols);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, compact);
        } else try normalizeRenderedBlockTail(alloc, kind, e.bytes),
        .semantic_notice => |e| blk: {
            if (isContinuationNotice(e.topic)) {
                const body = try e.body.render(alloc, styles.locale);
                defer alloc.free(body);
                const note = try renderContinuationNote(alloc, body, styles, cols);
                break :blk try normalizeOwnedRenderedBlock(alloc, kind, note);
            }
            if (evidence_card_notice.is_card_notice(e.topic)) {
                // Glyphs and words carry every verdict; NO_COLOR writes none.
                const palette: evidence_card_notice.Palette = if (io_mod.getenv("NO_COLOR") != null) .{} else .{
                    .label = styles.system_notice_label_style,
                    .ok = styles.notice_success_style,
                    .fail = styles.notice_error_style,
                    .warn = styles.notice_warning_style,
                    .dim = styles.dim_style,
                    .reset = styles.reset_style,
                };
                const body = try e.body.render(alloc, styles.locale);
                defer alloc.free(body);
                const card = try evidence_card_notice.render_block(alloc, body, palette, @min(@as(usize, cols), assistant_wrap.readable_measure_cells + 2));
                break :blk try normalizeOwnedRenderedBlock(alloc, kind, card);
            }
            const rendered = try renderSemanticNotice(
                alloc,
                .{
                    .topic = e.topic,
                    .tone = e.tone,
                    .body = e.body,
                    .visibility = e.visibility,
                },
                styles,
                cols,
            );
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, rendered);
        },
        .user_turn => |e| blk: {
            const card = try user_message_card.buildCorrectedUserPromptCardInterruptible(
                alloc,
                e.turn,
                cols,
                e.skill_tokens,
                switch (presentation) {
                    .compact => .marker,
                    .full => .full,
                },
                checkpoint,
                styles.locale,
            );
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, card);
        },
        .assistant_turn => |e| blk: {
            const wrapped = try assistant_wrap.wrapTranscriptAssistantTextWithFinalityInterruptible(
                alloc,
                e.segments.text.items,
                cols,
                !e.continues_message,
                checkpoint,
            );
            const trimmed = trimAssistantBlockHead(wrapped.bytes);
            const trimmed_head_bytes = wrapped.bytes.len - trimmed.len;
            var block = try normalizeOwnedRenderedBlockWithAllocation(
                alloc,
                kind,
                trimmed,
                wrapped.bytes,
            );
            block.assistant_finalized_prefix_bytes =
                wrapped.finalized_prefix_bytes -| trimmed_head_bytes;
            break :blk block;
        },
        .assistant_table => |e| blk: {
            const gutter = assistant_wrap.gutterWidth(cols);
            const rendered = try renderTableForTranscript(alloc, e.table, cols -| gutter);
            defer mem_utils.free(alloc, rendered);
            const prefixed = try assistant_wrap.prefixStructuralRows(alloc, rendered, gutter);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, prefixed);
        },
        .assistant_code_block => |e| blk: {
            const gutter = assistant_wrap.gutterWidth(cols);
            const rendered = try renderCodeBlockForTranscriptWithTheme(
                alloc,
                e.block,
                cols -| gutter,
                styles.code_highlight_theme,
            );
            defer mem_utils.free(alloc, rendered);
            const prefixed = try assistant_wrap.prefixStructuralRows(alloc, rendered, gutter);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, prefixed);
        },
        .assistant_thematic_rule => blk: {
            const rendered = try renderThematicRuleForTranscript(alloc, cols);
            break :blk .{
                .kind = kind,
                .bytes = rendered,
                .stored_tail_newlines = 0,
                .allocation = rendered,
                .owned = true,
            };
        },
        .turn_outline => |e| blk: {
            const outline_styles: turn_outline_presentation.Styles = if (styles.reset_style.len == 0) .{} else .current();
            // Inline keeps one summary row; Ctrl+O keeps the full checklist.
            const rendered = switch (presentation) {
                .compact => try turn_outline_presentation.renderSummary(alloc, e.checklist, e.duration_ms, cols, outline_styles, styles.locale),
                .full => try turn_outline_presentation.renderChecklist(alloc, e.checklist, e.duration_ms, cols, outline_styles),
            };
            break :blk .{
                .kind = kind,
                .bytes = rendered,
                .stored_tail_newlines = 0,
                .allocation = rendered,
                .owned = true,
            };
        },
        .visual_card => |e| blk: {
            const rendered = try renderVisualCard(alloc, e.block_json, cols, styles);
            break :blk try normalizeOwnedRenderedBlock(alloc, kind, rendered);
        },
    };
}

/// The card carries SGR only, never terminal graphics; an unparsable block
/// renders as an empty card rather than failing the transcript paint.
fn renderVisualCard(alloc: Allocator, block_json: []const u8, cols: u16, styles: Styles) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const block = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), block_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.json.Value{ .object = .empty },
    };
    const theme = if (styles.reset_style.len == 0 or !shared_theme.colorEnabled()) visual_draw.neutral_theme else shared_theme.current();
    return ui_visual.inline_card.renderInlineCard(alloc, block, cols, theme, styles.locale);
}

fn normalizeOwnedRenderedBlock(
    alloc: Allocator,
    kind: TranscriptBlockKind,
    bytes: []const u8,
) !RenderedBlock {
    return normalizeOwnedRenderedBlockWithAllocation(alloc, kind, bytes, bytes);
}

fn normalizeOwnedRenderedBlockWithAllocation(
    alloc: Allocator,
    kind: TranscriptBlockKind,
    bytes: []const u8,
    allocation: []const u8,
) !RenderedBlock {
    errdefer mem_utils.free(alloc, allocation);
    var block = try normalizeRenderedBlockTail(alloc, kind, bytes);
    if (block.owned) {
        mem_utils.free(alloc, allocation);
    } else {
        block.allocation = allocation;
        block.owned = true;
    }
    return block;
}

pub fn renderEntriesForFullPresentationInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    sink: *const FullPresentationSink,
    out: *std.Io.Writer.Allocating,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    var sequence: BlockSequenceState = .{};

    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        const entry_id = entry.id();
        if (sink.skip_entry(sink.context, entry, entry_index)) {
            try sink.before_entry(sink.context, entry_id, out);
            continue;
        }

        if (sink.override_kind(sink.context, entry)) |kind| {
            const begins_turn = if (sink.begins_turn) |check| check(sink.context, entry) else false;
            const separator_count = if (begins_turn) (if (sequence.emitted_any) @as(u16, 2) - @intFromBool(sequence.previous_ends_with_newline) else @as(u16, 1)) else sequence.separatorNewlineCountBefore(kind);
            try out.writer.splatByteAll('\n', separator_count);
            try sink.before_entry(sink.context, entry_id, out);
            const override_ends_with_newline = try sink.append_override(sink.context, entry, out);
            const detail = try sink.append_detail(sink.context, entry_id, out);
            sequence.observe(
                kind,
                if (detail.attached) detail.ends_with_newline else override_ends_with_newline,
                0,
            );
            continue;
        }

        const block = try renderEntryToBlockForPresentationInterruptible(
            alloc,
            entry,
            cols,
            styles,
            .full,
            checkpoint,
        );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;

        const begins_turn = if (sink.begins_turn) |check| check(sink.context, entry) else false;
        const separator_count = if (begins_turn) (if (sequence.emitted_any) @as(u16, 2) - @intFromBool(sequence.previous_ends_with_newline) else @as(u16, 1)) else sequence.separatorNewlineCountBefore(block.kind);
        try out.writer.splatByteAll('\n', separator_count);
        try sink.before_entry(sink.context, entry_id, out);
        if (sink.append_entry) |append_entry| {
            try append_entry(sink.context, entry, block.bytes, out);
        } else {
            try out.writer.writeAll(block.bytes);
        }
        const detail = try sink.append_detail(sink.context, entry_id, out);
        sequence.observe(block.kind, detail.ends_with_newline, if (detail.attached) 0 else block.stored_tail_newlines);
    }

    try out.writer.splatByteAll('\n', sequence.finalNewlineCount());
}

fn renderedBlockHasContent(block: RenderedBlock) bool {
    return block.bytes.len > 0;
}

pub fn leadingWelcomeCutLine(alloc: Allocator, entries: []const TranscriptEntry, cols: u16, styles: Styles) !?usize {
    if (entries.len == 0) return null;
    for (entries[1..]) |entry| {
        switch (entry) {
            .user_turn, .assistant_turn, .assistant_table, .assistant_code_block, .assistant_thematic_rule, .turn_outline, .visual_card => return null,
            .raw_bytes, .semantic_notice => {},
        }
    }
    const boundary = try leadingWelcomeBoundary(alloc, entries, cols, styles) orelse return null;
    return boundary.full_cut_line;
}

pub const LeadingWelcomeBoundary = struct {
    full_cut_line: usize,
    tail_replay_line: usize,
};

pub fn leadingWelcomeBoundary(alloc: Allocator, entries: []const TranscriptEntry, cols: u16, styles: Styles) !?LeadingWelcomeBoundary {
    if (entries.len == 0) return null;
    if (entries[0] != .raw_bytes or entries[0].raw_bytes.class != .welcome) return null;

    const welcome_block = try renderEntryToBlock(alloc, entries[0], cols, styles);
    defer welcome_block.deinit(alloc);
    if (!renderedBlockHasContent(welcome_block)) return null;
    const welcome_line_count = renderedHardLineCount(welcome_block.bytes);

    var next_kind: ?TranscriptBlockKind = null;
    for (entries[1..]) |entry| {
        const next_block = try renderEntryToBlock(alloc, entry, cols, styles);
        defer next_block.deinit(alloc);
        if (!renderedBlockHasContent(next_block)) continue;
        next_kind = next_block.kind;
        break;
    }
    const following_kind = next_kind orelse return null;

    var prefix: std.ArrayList(u8) = .empty;
    defer prefix.deinit(alloc);
    try prefix.appendSlice(alloc, welcome_block.bytes);
    try appendBlockSeparator(&prefix, alloc, default_block_gap_policy.gapBetween(welcome_block.kind, following_kind));

    return .{
        .full_cut_line = renderedHardLineCount(prefix.items),
        .tail_replay_line = welcome_line_count - 1,
    };
}

fn renderedHardLineCount(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var total: usize = 1;
    for (bytes[0 .. bytes.len - 1]) |byte| {
        if (byte == '\n') total += 1;
    }
    return total;
}

const RenderedEntries = struct {
    bytes: []u8,
    target_entry_start_line: ?usize,
    target_entry_start_byte: ?usize,
};

pub const BlockSequenceState = struct {
    previous_kind: ?TranscriptBlockKind = null,
    previous_ends_with_newline: bool = false,
    emitted_any: bool = false,
    final_tail_newlines: usize = 0,

    fn gapRowsBefore(self: BlockSequenceState, next_kind: TranscriptBlockKind) u16 {
        if (!self.emitted_any) return 0;
        return default_block_gap_policy.gapBetween(self.previous_kind.?, next_kind);
    }

    fn separatorNewlineCountBefore(self: BlockSequenceState, next_kind: TranscriptBlockKind) u16 {
        if (!self.emitted_any) return 0;
        return blockSeparatorNewlineCount(self.previous_kind.?, next_kind) -| @intFromBool(self.previous_ends_with_newline);
    }

    fn observe(
        self: *BlockSequenceState,
        kind: TranscriptBlockKind,
        ends_with_newline: bool,
        tail_newlines: usize,
    ) void {
        self.previous_kind = kind;
        self.previous_ends_with_newline = ends_with_newline;
        self.final_tail_newlines = tail_newlines;
        self.emitted_any = true;
    }

    pub fn finalNewlineCount(self: BlockSequenceState) u16 {
        if (!self.emitted_any) return 0;
        return finalBlockTailNewlineCount(self.final_tail_newlines);
    }
};

pub const EntryRenderCacheSlot = struct {
    byte_start: usize = 0,
    byte_end: usize = 0,
    sequence_after: BlockSequenceState = .{},
};

pub const RenderedEntriesSlice = struct {
    bytes: []u8,
    final_sequence: BlockSequenceState,
    final_newlines_len: u16,
};

const RenderEntriesOptions = struct {
    target_entry_id: ?u32 = null,
    target_byte_entry_id: ?u32 = null,
    finality_entry_ids: []const u32 = &.{},
    finality_entry_floor_bytes: []?usize = &.{},
    omitted_entry_id: ?u32 = null,
    entry_actions: []const EntryRenderAction = &.{},
    summary_entry_ids: []const ?u32 = &.{},
    summary_transcript_indices: []usize = &.{},
    line_provenance: ?*std.ArrayList(LineProvenance) = null,
    entry_overrides: []const EntryRenderOverride = &.{},

    fn resetSummaryIndices(self: RenderEntriesOptions) void {
        std.debug.assert(self.summary_entry_ids.len == self.summary_transcript_indices.len);
        @memset(self.summary_transcript_indices, 0);
    }

    fn shouldOmit(
        self: RenderEntriesOptions,
        entry_index: usize,
        entry: TranscriptEntry,
    ) bool {
        if (self.omitted_entry_id == entry.id()) return true;
        if (self.entry_actions.len == 0) return false;
        return self.entry_actions[entry_index] == .hide;
    }

    fn overrideForEntry(
        self: RenderEntriesOptions,
        entry_index: usize,
        entry: TranscriptEntry,
    ) ?EntryRenderOverride {
        if (self.entry_actions.len > 0) {
            return switch (self.entry_actions[entry_index]) {
                .override => |override| .{
                    .entry_id = entry.id(),
                    .kind = override.kind,
                    .bytes = override.bytes,
                    .line_provenance = override.line_provenance,
                },
                .keep, .hide => null,
            };
        }
        for (self.entry_overrides) |override| {
            if (override.entry_id == entry.id()) return override;
        }
        return null;
    }
};

const RenderEntriesBuilder = struct {
    out: std.ArrayList(u8) = .empty,
    sequence: BlockSequenceState = .{},
    line_index: usize = 0,
    target_entry_start_line: ?usize = null,
    target_entry_start_byte: ?usize = null,

    fn deinit(self: *RenderEntriesBuilder, alloc: Allocator) void {
        self.out.deinit(alloc);
    }

    fn appendSeparatorBefore(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        next_kind: TranscriptBlockKind,
        provenance: ?*std.ArrayList(LineProvenance),
    ) !void {
        if (!self.sequence.emitted_any) return;

        const gap_rows = self.sequence.gapRowsBefore(next_kind);
        const separator_newlines = self.sequence.separatorNewlineCountBefore(next_kind);
        try self.out.appendNTimes(alloc, '\n', separator_newlines);
        self.line_index += separator_newlines;
        if (provenance) |lines| {
            var gap_index: u16 = 0;
            while (gap_index < gap_rows) : (gap_index += 1) {
                try lines.append(alloc, .block_separator);
            }
        }
        telemetry.log(
            .debug,
            "transcript.block_gap",
            .{},
            "prev={s} next={s} rows={d}",
            .{ @tagName(self.sequence.previous_kind.?), @tagName(next_kind), gap_rows },
        );
    }

    fn appendBlockProvenance(
        alloc: Allocator,
        provenance: ?*std.ArrayList(LineProvenance),
        entry: TranscriptEntry,
        block: RenderedBlock,
    ) !void {
        const lines = provenance orelse return;
        const source = LineProvenance{ .entry = .{
            .entry_id = entry.id(),
            .entry_class = entryClassForEntry(entry),
        } };
        var block_line: usize = 0;
        const block_lines = renderedHardLineCount(block.bytes);
        while (block_line < block_lines) : (block_line += 1) {
            try lines.append(alloc, source);
        }
    }

    fn appendBlock(
        self: *RenderEntriesBuilder,
        alloc: Allocator,
        entry: TranscriptEntry,
        block: RenderedBlock,
        options: RenderEntriesOptions,
        block_provenance: []const LineProvenance,
        checkpoint: ?*build_checkpoint.BuildCheckpoint,
    ) !void {
        try self.appendSeparatorBefore(alloc, block.kind, options.line_provenance);

        const entry_id = entry.id();
        if (options.target_entry_id == entry_id) self.target_entry_start_line = self.line_index;
        if (options.target_byte_entry_id == entry_id) self.target_entry_start_byte = self.out.items.len;
        for (options.finality_entry_ids, 0..) |finality_entry_id, index| {
            if (finality_entry_id == entry_id) {
                options.finality_entry_floor_bytes[index] = self.out.items.len +
                    (block.assistant_finalized_prefix_bytes orelse 0);
            }
        }
        for (options.summary_entry_ids, 0..) |summary_entry_id, index| {
            if (summary_entry_id != null and summary_entry_id.? == entry_id) {
                options.summary_transcript_indices[index] = self.line_index + 1;
            }
        }

        try self.out.appendSlice(alloc, block.bytes);
        if (block_provenance.len > 0) {
            if (options.line_provenance) |lines| {
                try lines.appendSlice(alloc, block_provenance[0..renderedHardLineCount(block.bytes)]);
            }
        } else try appendBlockProvenance(alloc, options.line_provenance, entry, block);
        for (block.bytes) |byte| {
            try build_checkpoint.tick(checkpoint);
            if (byte == '\n') self.line_index += 1;
        }
        self.sequence.observe(block.kind, false, block.stored_tail_newlines);
    }

    fn finish(self: *RenderEntriesBuilder, alloc: Allocator) !RenderedEntries {
        try self.out.appendNTimes(alloc, '\n', self.sequence.finalNewlineCount());
        return .{
            .bytes = try self.out.toOwnedSlice(alloc),
            .target_entry_start_line = self.target_entry_start_line,
            .target_entry_start_byte = self.target_entry_start_byte,
        };
    }
};

/// Reflows structured entries at paint-time width and centralizes block spacing.
fn renderEntries(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: RenderEntriesOptions,
) !RenderedEntries {
    return renderEntriesInterruptible(alloc, entries, cols, styles, options, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn renderEntriesInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: RenderEntriesOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !RenderedEntries {
    std.debug.assert(options.finality_entry_ids.len == options.finality_entry_floor_bytes.len);
    options.resetSummaryIndices();
    if (options.entry_actions.len > 0) {
        std.debug.assert(options.entry_actions.len == entries.len);
    }

    var builder: RenderEntriesBuilder = .{};
    errdefer builder.deinit(alloc);

    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        if (!isEntryVisibleInCompactPresentation(entry) or options.shouldOmit(entry_index, entry)) continue;
        if (options.overrideForEntry(entry_index, entry)) |override| {
            const block = try normalizeRenderedBlockTail(
                alloc,
                override.kind,
                override.bytes,
            );
            defer block.deinit(alloc);
            if (!renderedBlockHasContent(block)) continue;
            try builder.appendBlock(alloc, entry, block, options, override.line_provenance, checkpoint);
            continue;
        }
        const block = try renderEntryToBlockForPresentationInterruptible(
            alloc,
            entry,
            cols,
            styles,
            .compact,
            checkpoint,
        );
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) continue;

        try builder.appendBlock(alloc, entry, block, options, &.{}, checkpoint);
    }

    return builder.finish(alloc);
}

pub fn renderEntriesToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{})).bytes;
}

pub fn renderEntriesWithProjectionToBytes(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    entry_actions: []const EntryRenderAction,
) ![]u8 {
    return (try renderEntries(alloc, entries, cols, styles, .{
        .entry_actions = entry_actions,
    })).bytes;
}

/// Renders a contiguous suffix slice of `entries` starting from `initial_sequence`
/// and `base_byte_offset`, recording per-entry uncapped byte offsets and trailing
/// block-kind sequence state into `slots_out`.
pub fn renderEntriesSliceWithSequence(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    initial_sequence: BlockSequenceState,
    base_byte_offset: usize,
    cols: u16,
    styles: Styles,
    entry_actions: []const EntryRenderAction,
    slots_out: []EntryRenderCacheSlot,
) !RenderedEntriesSlice {
    std.debug.assert(slots_out.len == entries.len);
    if (entry_actions.len > 0) {
        std.debug.assert(entry_actions.len == entries.len);
    }

    const options: RenderEntriesOptions = .{
        .entry_actions = entry_actions,
    };

    var builder: RenderEntriesBuilder = .{
        .sequence = initial_sequence,
    };
    errdefer builder.deinit(alloc);

    for (entries, 0..) |entry, entry_index| {
        const byte_start = base_byte_offset + builder.out.items.len;
        if (!isEntryVisibleInCompactPresentation(entry) or options.shouldOmit(entry_index, entry)) {
            slots_out[entry_index] = .{
                .byte_start = byte_start,
                .byte_end = byte_start,
                .sequence_after = builder.sequence,
            };
            continue;
        }
        if (options.overrideForEntry(entry_index, entry)) |override| {
            const block = try normalizeRenderedBlockTail(
                alloc,
                override.kind,
                override.bytes,
            );
            defer block.deinit(alloc);
            if (!renderedBlockHasContent(block)) {
                slots_out[entry_index] = .{
                    .byte_start = byte_start,
                    .byte_end = byte_start,
                    .sequence_after = builder.sequence,
                };
                continue;
            }
            try builder.appendBlock(alloc, entry, block, options, override.line_provenance, null);
            slots_out[entry_index] = .{
                .byte_start = byte_start,
                .byte_end = base_byte_offset + builder.out.items.len,
                .sequence_after = builder.sequence,
            };
            continue;
        }
        const block = renderEntryToBlockForPresentationInterruptible(
            alloc,
            entry,
            cols,
            styles,
            .compact,
            null,
        ) catch |err| switch (err) {
            error.InputPending => unreachable,
            else => |other| return other,
        };
        defer block.deinit(alloc);
        if (!renderedBlockHasContent(block)) {
            slots_out[entry_index] = .{
                .byte_start = byte_start,
                .byte_end = byte_start,
                .sequence_after = builder.sequence,
            };
            continue;
        }
        try builder.appendBlock(alloc, entry, block, options, &.{}, null);
        slots_out[entry_index] = .{
            .byte_start = byte_start,
            .byte_end = base_byte_offset + builder.out.items.len,
            .sequence_after = builder.sequence,
        };
    }

    const final_newlines_len = builder.sequence.finalNewlineCount();
    const final_sequence = builder.sequence;
    const rendered = try builder.finish(alloc);
    return .{
        .bytes = rendered.bytes,
        .final_sequence = final_sequence,
        .final_newlines_len = final_newlines_len,
    };
}

pub fn renderedEntryStartLine(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    entry_id: u32,
    cols: u16,
    styles: Styles,
) !?usize {
    const rendered = try renderEntries(alloc, entries, cols, styles, .{ .target_entry_id = entry_id });
    defer mem_utils.free(alloc, rendered.bytes);
    return rendered.target_entry_start_line;
}

pub const TranscriptPreparationBytes = struct {
    bytes: []u8,
    trailing_boundary_blank_rows: u16,
    target_entry_start_line: ?usize = null,
    target_entry_start_byte: ?usize = null,
    folded_summary_indices: []usize,
    line_provenance: []const LineProvenance = &.{},

    pub fn deinit(self: *TranscriptPreparationBytes, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
        mem_utils.free(alloc, self.folded_summary_indices);
        if (self.line_provenance.len > 0) mem_utils.free(alloc, self.line_provenance);
        self.* = undefined;
    }
};

pub const TranscriptPreparationOptions = struct {
    target_entry_id: ?u32 = null,
    target_byte_entry_id: ?u32 = null,
    finality_entry_ids: []const u32 = &.{},
    /// Parallel to `finality_entry_ids`. Each rendered nomination writes the
    /// first byte that remains mutable; immutable entries use their start.
    finality_entry_floor_bytes: []?usize = &.{},
    omitted_entry_id: ?u32 = null,
    entry_actions: []const EntryRenderAction = &.{},
    folded_summary_entry_ids: []const ?u32 = &.{},
    capture_provenance: bool = false,
    entry_overrides: []const EntryRenderOverride = &.{},
};

pub fn renderEntriesForPreparation(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: TranscriptPreparationOptions,
) !TranscriptPreparationBytes {
    return renderEntriesForPreparationInterruptible(
        alloc,
        entries,
        cols,
        styles,
        options,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn renderEntriesForPreparationInterruptible(
    alloc: Allocator,
    entries: []const TranscriptEntry,
    cols: u16,
    styles: Styles,
    options: TranscriptPreparationOptions,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptPreparationBytes {
    const summary_indices = try alloc.alloc(usize, options.folded_summary_entry_ids.len);
    errdefer mem_utils.free(alloc, summary_indices);
    var line_provenance: std.ArrayList(LineProvenance) = .empty;
    errdefer line_provenance.deinit(alloc);
    const rendered = try renderEntriesInterruptible(
        alloc,
        entries,
        cols,
        styles,
        .{
            .target_entry_id = options.target_entry_id,
            .target_byte_entry_id = options.target_byte_entry_id,
            .finality_entry_ids = options.finality_entry_ids,
            .finality_entry_floor_bytes = options.finality_entry_floor_bytes,
            .omitted_entry_id = options.omitted_entry_id,
            .entry_actions = options.entry_actions,
            .summary_entry_ids = options.folded_summary_entry_ids,
            .summary_transcript_indices = summary_indices,
            .line_provenance = if (options.capture_provenance) &line_provenance else null,
            .entry_overrides = options.entry_overrides,
        },
        checkpoint,
    );
    errdefer mem_utils.free(alloc, rendered.bytes);

    const boundary = splitTrailingBoundaryRows(rendered.bytes);
    const kept_line_count = renderedHardLineCount(rendered.bytes[0..boundary.content_len]);
    if (options.capture_provenance) {
        std.debug.assert(kept_line_count <= line_provenance.items.len);
        line_provenance.items.len = kept_line_count;
    }
    const owned_provenance = if (options.capture_provenance)
        try line_provenance.toOwnedSlice(alloc)
    else
        &.{};
    errdefer if (owned_provenance.len > 0) mem_utils.free(alloc, owned_provenance);
    if (boundary.content_len == rendered.bytes.len) {
        return .{
            .bytes = rendered.bytes,
            .trailing_boundary_blank_rows = boundary.blank_rows,
            .target_entry_start_line = rendered.target_entry_start_line,
            .target_entry_start_byte = rendered.target_entry_start_byte,
            .folded_summary_indices = summary_indices,
            .line_provenance = owned_provenance,
        };
    }

    const trimmed = try mem_utils.dupe(alloc, rendered.bytes[0..boundary.content_len]);
    mem_utils.free(alloc, rendered.bytes);
    return .{
        .bytes = trimmed,
        .trailing_boundary_blank_rows = boundary.blank_rows,
        .target_entry_start_line = rendered.target_entry_start_line,
        .target_entry_start_byte = rendered.target_entry_start_byte,
        .folded_summary_indices = summary_indices,
        .line_provenance = owned_provenance,
    };
}

test "interruptible compact preparation checks inside one oversized assistant entry" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{.{ .assistant_turn = .{ .id = 1, .segments = .{} } }};
    defer entries[0].assistant_turn.segments.deinit(alloc);
    try entries[0].assistant_turn.segments.text.appendNTimes(alloc, 'x', 16 * 1024);

    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);
    try std.testing.expectError(
        error.InputPending,
        renderEntriesForPreparationInterruptible(alloc, &entries, 80, .{}, .{}, &checkpoint),
    );
}

const BoundarySplit = struct {
    content_len: usize,
    blank_rows: u16,
};

/// Preparation flow excludes the final cursor-only LF and blank boundary rows.
/// Segmented consumers retain those source bytes if they later become interior.
pub fn splitTrailingBoundaryRows(bytes: []const u8) BoundarySplit {
    var blank_rows: usize = 0;
    var content_len = if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes.len - 1 else bytes.len;
    while (content_len > 0) {
        const line_start = if (std.mem.findScalarLast(u8, bytes[0..content_len], '\n')) |newline|
            newline + 1
        else
            0;
        if (!isBoundaryBlankLine(bytes[line_start..content_len])) break;
        blank_rows += 1;
        content_len = if (line_start > 0) line_start - 1 else 0;
    }

    return .{
        .content_len = content_len,
        .blank_rows = @intCast(@min(blank_rows, @as(usize, std.math.maxInt(u16)))),
    };
}

fn isBoundaryBlankLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (byte == 0x1b) {
            const end = display_width.ansiSequenceEnd(line, i);
            i = end;
            continue;
        }
        switch (byte) {
            ' ', '\t', '\r' => i += 1,
            else => return false,
        }
    }
    return true;
}

pub fn stripTrailingNewline(text: []const u8) []const u8 {
    if (text.len > 0 and text[text.len - 1] == '\n') return text[0 .. text.len - 1];
    return text;
}

fn trimAssistantBlockHead(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len and text[start] == '\n') : (start += 1) {}
    return text[start..];
}

pub fn isVisuallyBlankLine(text: []const u8) bool {
    return display_width.visibleWidthIgnoringAnsi(stripTrailingNewline(text)) == 0;
}

pub fn trimBlockTail(bytes: []const u8) []const u8 {
    var end = if (trailingAnsiOnlySuffixAfterFinalNewline(bytes)) |suffix| bytes.len - suffix.len else bytes.len;
    while (end > 0 and bytes[end - 1] == '\n') : (end -= 1) {}
    return bytes[0..end];
}

fn isAnsiOnlyTail(bytes: []const u8) bool {
    if (bytes.len == 0) return false;

    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] != 0x1b) return false;
        const next = display_width.ansiSequenceEnd(bytes, i);
        i = next;
    }
    return true;
}

fn trailingAnsiOnlySuffixAfterFinalNewline(bytes: []const u8) ?[]const u8 {
    if (bytes.len == 0 or bytes[bytes.len - 1] == '\n') return null;
    const newline = std.mem.findScalarLast(u8, bytes, '\n') orelse return null;
    const suffix = bytes[newline + 1 ..];
    return if (isAnsiOnlyTail(suffix)) suffix else null;
}

fn normalizeRenderedBlockTail(alloc: Allocator, kind: TranscriptBlockKind, bytes: []const u8) !RenderedBlock {
    const ansi_suffix = trailingAnsiOnlySuffixAfterFinalNewline(bytes);
    const logical_end = if (ansi_suffix) |suffix| bytes.len - suffix.len else bytes.len;
    var tail_newlines: usize = 0;
    var content_end = logical_end;
    while (content_end > 0 and bytes[content_end - 1] == '\n') : (content_end -= 1) {
        tail_newlines += 1;
    }

    if (ansi_suffix) |suffix| {
        if (tail_newlines > 0) {
            const normalized = try alloc.alloc(u8, content_end + suffix.len);
            @memcpy(normalized[0..content_end], bytes[0..content_end]);
            @memcpy(normalized[content_end..], suffix);
            return .{
                .kind = kind,
                .bytes = normalized,
                .stored_tail_newlines = tail_newlines,
                .allocation = normalized,
                .owned = true,
            };
        }
    }

    return .{
        .kind = kind,
        .bytes = bytes[0..content_end],
        .stored_tail_newlines = tail_newlines,
        .owned = false,
    };
}

pub fn tailVisibleBlockKind(entries: []const TranscriptEntry) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(entries, null, &.{}, .full);
}

pub fn compactTailVisibleBlockKindForProjection(
    entries: []const TranscriptEntry,
    omitted_entry_id: ?u32,
    entry_actions: []const EntryRenderAction,
) ?TranscriptBlockKind {
    return tailVisibleBlockKindOmittingEntries(
        entries,
        omitted_entry_id,
        entry_actions,
        .compact,
    );
}

fn tailVisibleBlockKindOmittingEntries(
    entries: []const TranscriptEntry,
    omitted_entry_id: ?u32,
    entry_actions: []const EntryRenderAction,
    presentation: TranscriptPresentation,
) ?TranscriptBlockKind {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        const entry = entries[index];
        if (omitted_entry_id == entry.id()) continue;
        if (entry_actions.len > 0) {
            std.debug.assert(entry_actions.len == entries.len);
            if (entry_actions[index] == .hide) continue;
        }
        if (presentation == .compact and !isEntryVisibleInCompactPresentation(entry)) continue;
        switch (entry) {
            .raw_bytes => |e| {
                if (trimBlockTail(e.bytes).len == 0) continue;
                return blockKindForRawClass(e.class);
            },
            .semantic_notice => |e| {
                if (e.topic.len == 0 and noticeBodyIsEmpty(e.body)) continue;
                return blockKindForNoticeTone(e.tone);
            },
            .user_turn => return .user_turn,
            .assistant_turn => |e| {
                if (e.segments.text.items.len == 0) continue;
                return .assistant_turn;
            },
            .assistant_table => return .assistant_table,
            .assistant_code_block => return .assistant_code_block,
            .assistant_thematic_rule => return .assistant_thematic_rule,
            .turn_outline => return blockKindForEntry(entry),
            .visual_card => return .visual_card,
        }
    }
    return null;
}

pub fn footerBoundaryGapRowsForTail(kind: ?TranscriptBlockKind) u16 {
    return switch (kind orelse return 0) {
        .assistant_turn,
        .turn_summary,
        .tool_status,
        .system_notice,
        .error_notice,
        .cancel_notice,
        .subagent_status,
        .turn_checklist,
        => 1,
        else => 0,
    };
}

fn appendBlockSeparator(out: *std.ArrayList(u8), alloc: Allocator, gap_rows: u16) !void {
    try out.appendNTimes(alloc, '\n', 1 + gap_rows);
}

pub fn blockSeparatorNewlineCount(prev: TranscriptBlockKind, next: TranscriptBlockKind) u16 {
    return 1 + default_block_gap_policy.gapBetween(prev, next);
}

fn finalBlockTailNewlineCount(stored_tail_newlines: usize) u16 {
    return if (stored_tail_newlines == 0) 0 else if (stored_tail_newlines > 1) 2 else 1;
}

pub const RenderedBlock = struct {
    kind: TranscriptBlockKind,
    bytes: []const u8,
    stored_tail_newlines: usize,
    allocation: []const u8 = &.{},
    owned: bool = false,
    assistant_finalized_prefix_bytes: ?usize = null,

    pub fn deinit(self: RenderedBlock, alloc: Allocator) void {
        if (self.owned) mem_utils.free(alloc, self.allocation);
    }
};

fn deinitTestEntries(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator) void {
    for (entries.items) |*entry| entry.deinit(alloc);
    entries.deinit(alloc);
}

fn appendRawTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8, class: RawEntryClass) !void {
    const bytes = try mem_utils.dupe(alloc, text);
    errdefer mem_utils.free(alloc, bytes);
    try entries.append(alloc, .{ .raw_bytes = .{ .id = id, .bytes = bytes, .class = class } });
}

fn appendAssistantTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8) !void {
    var segments: AssistantTurnSegments = .{};
    errdefer segments.deinit(alloc);
    try segments.text.appendSlice(alloc, text);
    try entries.append(alloc, .{ .assistant_turn = .{ .id = id, .continues_message = true, .segments = segments } });
}

fn appendWithoutAsciiWhitespace(out: *std.ArrayList(u8), alloc: Allocator, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        ' ', '\t', '\r', '\n' => {},
        else => try out.append(alloc, byte),
    };
}

test "semantic notice tree branches align with the header while wrapped prose stays indented" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, cols: u16, expected: []const u8 }{
        .{ .body = "2 skills loaded\n├ Loaded alpha\n└ Loaded beta", .cols = 40, .expected = "* 2 skills loaded\n├ Loaded alpha\n└ Loaded beta" },
        .{ .body = "Ready\n└ alpha beta gamma", .cols = 12, .expected = "* Ready\n└ alpha beta\n  gamma" },
        .{ .body = "alpha └ beta", .cols = 8, .expected = "* alpha\n  └ beta" },
        .{ .body = "Ready\nordinary prose", .cols = 40, .expected = "* Ready\n  ordinary prose" },
    };
    for (cases) |case| {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .neutral, .body = .{ .literal = case.body } }, .{}, case.cols);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.expected, rendered);
    }
    const styled = try renderSemanticNotice(alloc, .{
        .topic = "",
        .tone = .neutral,
        .body = .{ .literal = cases[0].body },
    }, .{ .system_notice_text_style = "\x1b[37m", .reset_style = "\x1b[0m" }, 40);
    defer alloc.free(styled);
    var grid = try vt_emulator.Grid.init(alloc, 40, 4);
    defer grid.deinit();
    try grid.feed(styled);
    try std.testing.expectEqual(@as(u21, '*'), grid.cellAt(1, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '├'), grid.cellAt(2, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '└'), grid.cellAt(3, 1).?.codepoint);
}

test "semantic notice wraps words paths UTF-8 and explicit newlines without truncation" {
    const alloc = std.testing.allocator;
    const body = "alpha beta/gamma/delta\n東京🙂 final-token";
    var logical: std.ArrayList(u8) = .empty;
    defer logical.deinit(alloc);
    try appendWithoutAsciiWhitespace(&logical, alloc, "i system: ");
    try appendWithoutAsciiWhitespace(&logical, alloc, body);

    for ([_]u16{ 0, 1, 2, 3, 6, 12, 18 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, .{
            .topic = "system",
            .tone = .information,
            .body = .{ .literal = body },
        }, .{}, cols);
        defer alloc.free(rendered);
        try std.testing.expect(std.unicode.utf8ValidateSlice(rendered));

        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(alloc);
        try appendWithoutAsciiWhitespace(&normalized, alloc, rendered);
        try std.testing.expectEqualStrings(logical.items, normalized.items);

        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= @max(cols, 2));
        }
    }

    const words = try renderSemanticNotice(alloc, .{
        .topic = "x",
        .tone = .information,
        .body = .{ .literal = "one two\nthree" },
    }, .{}, 9);
    defer alloc.free(words);
    try std.testing.expectEqualStrings("i x: one\n  two\n  three", words);
}

test "renderCodeBlockForTranscript gives code a quiet caption and an open rail" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "python");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, "def greet(name):\n    return f\"hello {name}\"\n    # a much longer trailing comment line that is wider");
    defer alloc.free(code);
    const block = assistant_presentation.CodeBlockPayload{ .language = language, .code = code };

    for ([_]u16{ 160, 120, 60, 30 }) |cols| {
        const rendered = try renderCodeBlockForTranscriptWithTheme(alloc, block, cols, .dark);
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rendered, "\n"), '\n');
        const caption = lines.first();
        try std.testing.expect(std.mem.find(u8, caption, language) != null);
        try std.testing.expectEqual(@as(usize, "  python".len), display_width.visibleWidthIgnoringAnsi(caption));
        var row_count: usize = 0;
        while (lines.next()) |line| : (row_count += 1) {
            try std.testing.expect(std.mem.find(u8, line, "│") != null);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(std.mem.find(u8, line, "─") == null);
        }
        try std.testing.expect(row_count >= 3);
    }

    shared_theme.setColorSupport(.none);
    defer shared_theme.setColorSupport(.full);
    const neutral = try renderCodeBlockForTranscriptWithTheme(alloc, block, 80, .dark);
    defer alloc.free(neutral);
    try std.testing.expect(std.mem.findScalar(u8, neutral, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, neutral, "│ def greet(name):") != null);
}

test "code panel wraps long lines at token boundaries with a hanging indent that copies back exactly" {
    const alloc = std.testing.allocator;
    const line = "    const capped = @min(self.base << self.attempt, self.max_delay_ms);";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendCodeLine(alloc, &out, line, 56, false);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items, "\n"), '\n');
    const first = rows.next().?;
    const second = rows.next().?;
    try std.testing.expect(rows.next() == null);
    // The identifier stays whole and the continuation hangs past the indent.
    try std.testing.expectEqualStrings("    const capped = @min(self.base << self.attempt, ", first);
    try std.testing.expectEqualStrings("      self.max_delay_ms);", second);
    // Dropping the continuation indent restores the source line byte for byte.
    const rejoined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ first, second[6..] });
    defer alloc.free(rejoined);
    try std.testing.expectEqualStrings(line, rejoined);
}

test "renderCodeBlockForTranscript bounds highlighted rows across every supported width" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "Zig");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, "  const value = \"ready\"; // comment \xe6\xbc\xa2");
    defer alloc.free(code);
    const block = assistant_presentation.CodeBlockPayload{
        .language = language,
        .code = code,
    };

    for (1..81) |cols| {
        const rendered = try renderCodeBlockForTranscriptWithTheme(alloc, block, @intCast(cols), .dark);
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
    }
}

test "mermaid invalid unsupported and narrow diagrams retain source panels" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "mermaid");
    defer alloc.free(language);
    for ([_][]const u8{
        "pie\n\"One\" : 1",
        "flowchart TD\nA -->",
        "flowchart TD\nA --> B\nclassDef special fill:red",
    }) |source| {
        const code = try alloc.dupe(u8, source);
        defer alloc.free(code);
        const rendered = try renderCodeBlockForTranscriptWithTheme(alloc, .{ .language = language, .code = code }, 80, .dark);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "mermaid") != null);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| try std.testing.expect(std.mem.find(u8, rendered, line) != null);
    }
    const code = try alloc.dupe(u8, "flowchart LR\nA[Start of workflow] --> B[Finish]");
    defer alloc.free(code);
    const narrow = try renderCodeBlockForTranscriptWithTheme(alloc, .{ .language = language, .code = code }, 12, .dark);
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "mermaid") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 12);
}

test "renderCodeBlockForTranscript contains CJK fallback color in ruled and unboxed rows" {
    const alloc = std.testing.allocator;
    const language = try alloc.dupe(u8, "zig");
    defer alloc.free(language);
    const code = try alloc.dupe(u8, " //abcdefghijklmnop\xe6\xbc\xa2");
    defer alloc.free(code);
    const block = assistant_presentation.CodeBlockPayload{
        .language = language,
        .code = code,
    };

    const ruled = try renderCodeBlockForTranscriptWithTheme(alloc, block, 6, .dark);
    defer alloc.free(ruled);
    var ruled_grid = try vt_emulator.Grid.init(alloc, 6, 24);
    defer ruled_grid.deinit();
    try ruled_grid.feed(ruled);
    try ruled_grid.feed("@");

    // The syntax color on the wide rune never reaches the rail, its spacing,
    // or the probe written after the last code row.
    var reference_grid = try vt_emulator.Grid.init(alloc, 2, 1);
    defer reference_grid.deinit();
    try reference_grid.feed(shared_theme.roleStyle(.border));
    try reference_grid.feed("b");
    try reference_grid.feed(shared_theme.reirin_dark.syntax.comment_style);
    try reference_grid.feed("c");
    const border_fg = reference_grid.cellAt(1, 1).?.style.fg;
    const comment_fg = reference_grid.cellAt(1, 2).?.style.fg;
    var ruled_wide_rune: ?vt_emulator.Cell = null;
    var rule_glyphs: usize = 0;
    var probed = false;
    var row: u16 = 1;
    while (row <= 24) : (row += 1) {
        var col: u16 = 1;
        while (col <= 6) : (col += 1) {
            const cell = ruled_grid.cellAt(row, col).?;
            if (cell.codepoint == '\u{6f22}') ruled_wide_rune = cell;
            if (cell.codepoint == '│') {
                rule_glyphs += 1;
                try std.testing.expect(cell.style.fg.eql(border_fg));
            }
            if (cell.codepoint == ' ' and col == 2) try std.testing.expect(cell.style.fg.eql(.default));
            if (cell.codepoint == '@') {
                probed = true;
                try std.testing.expect(cell.style.fg.eql(.default));
            }
        }
    }
    try std.testing.expect(probed);
    try std.testing.expect(rule_glyphs > 0);
    try std.testing.expect(ruled_wide_rune != null);
    try std.testing.expect(ruled_wide_rune.?.style.fg.eql(comment_fg));

    const unboxed = try renderCodeBlockForTranscriptWithTheme(alloc, block, 1, .dark);
    defer alloc.free(unboxed);
    var unboxed_grid = try vt_emulator.Grid.init(alloc, 1, 24);
    defer unboxed_grid.deinit();
    try unboxed_grid.feed(unboxed);
    try unboxed_grid.feed("z");

    var unboxed_fallback: ?vt_emulator.Cell = null;
    row = 1;
    while (row <= 24) : (row += 1) {
        const cell = unboxed_grid.cellAt(row, 1).?;
        if (cell.codepoint == '?') unboxed_fallback = cell;
        if (cell.codepoint == 'z') try std.testing.expect(cell.style.fg.eql(.default));
    }
    try std.testing.expect(unboxed_fallback != null);
    try std.testing.expect(unboxed_fallback.?.style.fg.eql(comment_fg));
}

fn appendUserTestEntry(entries: *std.ArrayList(TranscriptEntry), alloc: Allocator, id: u32, text: []const u8) !void {
    const text_dup = try mem_utils.dupe(alloc, text);
    errdefer mem_utils.free(alloc, text_dup);
    const images = try alloc.alloc(types.ImageAttachment, 0);
    errdefer mem_utils.free(alloc, images);
    try entries.append(alloc, .{ .user_turn = .{ .id = id, .turn = .{ .text = text_dup, .images = images } } });
}

test "leading welcome boundary remains available after a user turn" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 1, "welcome", .welcome);
    try appendUserTestEntry(&entries, alloc, 2, "hello");

    try std.testing.expectEqual(@as(?usize, null), try leadingWelcomeCutLine(alloc, entries.items, 80, .{}));
    const boundary = (try leadingWelcomeBoundary(alloc, entries.items, 80, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), boundary.full_cut_line);
    try std.testing.expectEqual(@as(usize, 0), boundary.tail_replay_line);
}

test "tool status preview truncates to two rows with deterministic markers, continuation indent, and explicit newlines" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, cols: u16, expected: []const u8 }{
        // Narrow widths use as many dots as fit.
        .{ .source = "abcdefg", .cols = 1, .expected = "a\n." },
        .{ .source = "abcdefg", .cols = 2, .expected = "ab\n.." },
        .{ .source = "abcdefg", .cols = 3, .expected = "abc\n..." },
        // Word wrap with an indented ordinary continuation.
        .{
            .source = "● Ran command with readable words that extend past line two",
            .cols = 24,
            .expected = "● Ran command with\n  readable words that...",
        },
        // A long unbroken value stays beside its label.
        .{
            .source = "● Searched INTENTIONALLY_LONG_SEARCH_QUERY_TO_VERIFY_SECOND_LINE_CONTINUATION_INDENTATION_AND_ELLIPSIS",
            .cols = 24,
            .expected = "● Searched INTENTIONALLY\n  _LONG_SEARCH_QUERY_...",
        },
        // Explicit newlines start a new row and still truncate.
        .{
            .source = "first command\nsecond command with a very long tail",
            .cols = 24,
            .expected = "first command\n  second command with...",
        },
    };
    for (cases) |case| {
        const out = try formatToolStatusPreview(alloc, case.source, case.cols);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "tool status preview reasserts ANSI before standalone continuations" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        source: []const u8,
        marker_color: u8,
    };
    const fixtures = [_]Fixture{
        .{ .source = "\x1b[38;5;243m●\x1b[0m\x1b[1m Running\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 243 },
        .{ .source = "\x1b[38;5;252m■\x1b[0m\x1b[1m\x1b[38;5;255m Cancelled\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 252 },
        .{ .source = "\x1b[38;5;252m●\x1b[0m\x1b[1m Ran\x1b[0m \x1b[38;5;245msleep waiting command words extend past line two\x1b[0m", .marker_color = 252 },
    };

    for (fixtures) |fixture| {
        const out = try formatToolStatusPreview(alloc, fixture.source, 24);
        defer alloc.free(out);

        const newline = std.mem.findScalar(u8, out, '\n') orelse return error.TestExpectedNewline;
        const continuation = out[newline + 1 ..];
        try std.testing.expect(std.mem.startsWith(u8, continuation, "\x1b[0m"));

        var first_row = try vt_emulator.Grid.init(alloc, 24, 1);
        defer first_row.deinit();
        try first_row.feed(out[0..newline]);
        try std.testing.expect(first_row.cellAt(1, 1).?.style.fg.eql(.{ .indexed = fixture.marker_color }));

        var continuation_row = try vt_emulator.Grid.init(alloc, 24, 1);
        defer continuation_row.deinit();
        try continuation_row.feed(continuation);
        var command_col: u16 = 1;
        while (continuation_row.cellAt(1, command_col).?.codepoint == ' ') : (command_col += 1) {}
        try std.testing.expect(continuation_row.cellAt(1, command_col).?.style.fg.eql(.{ .indexed = 245 }));
    }
}

test "full tool status reasserts ANSI before wrapped command continuations" {
    const alloc = std.testing.allocator;
    const source = "\x1b[38;5;252m●\x1b[0m\x1b[1m Ran\x1b[0m \x1b[38;5;245m" ++
        "printf command words that extend across several physical rows\x1b[0m";
    const out = try formatFullToolStatus(alloc, source, 24);
    defer alloc.free(out);

    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next() orelse return error.TestExpectedFirstToolStatusRow;
    var continuation_rows: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        continuation_rows += 1;

        var grid = try vt_emulator.Grid.init(alloc, 24, 1);
        defer grid.deinit();
        try grid.feed(line);

        var command_col: u16 = 1;
        while (grid.cellAt(1, command_col).?.codepoint == ' ') : (command_col += 1) {}
        try std.testing.expect(grid.cellAt(1, command_col).?.style.fg.eql(.{ .indexed = 245 }));
    }
    try std.testing.expect(continuation_rows >= 2);
}

test "tool status preview reflows the same source after resize" {
    const alloc = std.testing.allocator;
    const source = "● Failed sh -c 'printf OBSERVER_TOOL_STATUS >&2; exit 17' # this command is intentionally verbose so the failed status must wrap and truncate at the terminal boundary\n";
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 11, source, .tool_status);

    const wide = try renderEntriesToBytes(alloc, entries.items, 200, .{});
    defer alloc.free(wide);
    try std.testing.expectEqualStrings(source, wide);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "..."));
    try std.testing.expectEqual(@as(usize, 2), renderedHardLineCount(narrow));
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 80);
    }
    try std.testing.expectEqualStrings(source, entries.items[0].raw_bytes.bytes);
}

test "compact diff blocks reflow styled rows inside their gutters" {
    const alloc = std.testing.allocator;
    const source =
        "\x1b]9050;17\x07" ++
        "\x1b[38;5;245m  │ 2   CONTEXT_ROW_MARKER with a deliberately long value that must wrap inside the gutter\x1b[0m\n" ++
        "\x1b[38;5;252m  │ \x1b[38;5;203m3 -\x1b[38;5;252m REMOVED_ROW_MARKER with a deliberately long value that must wrap inside the gutter\x1b[0m\n" ++
        "\x1b[38;5;252m  │ \x1b[38;5;77m3 +\x1b[38;5;252m MUTATION_NEW_MARKER with a deliberately long replacement value that must wrap correctly in the diff preview\x1b[0m\n" ++
        "\x1b]9051;17\x07";
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendRawTestEntry(&entries, alloc, 17, source, .diff_block);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 48, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "\x1b[0m\n\x1b[38;5;245m  │     ") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "\x1b[0m\n\x1b[38;5;252m\x1b[38;5;203m\x1b[38;5;252m  │     ") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "\x1b[0m\n\x1b[38;5;252m\x1b[38;5;77m\x1b[38;5;252m  │     ") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "CONTEXT_ROW_MARKER") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "REMOVED_ROW_MARKER") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "MUTATION_NEW_MARKER") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "\x1b]9050;17\x07") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "\x1b]9051;17\x07") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        if (display_width.visibleWidthIgnoringAnsi(line) == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 48);
    }
    try std.testing.expectEqualStrings(source, entries.items[0].raw_bytes.bytes);
}

test "diff block reflow preserves fitting malformed and unicode rows" {
    const alloc = std.testing.allocator;
    const fitting = "\x1b[38;5;252m  │ \x1b[38;5;203m1 -\x1b[38;5;252m short λ value\x1b[0m\n";
    const wide = try reflowDiffBlock(alloc, fitting, 80);
    defer alloc.free(wide);
    try std.testing.expectEqualStrings(fitting, wide);

    const malformed = "\x1b[38;5;252m  │ not-a-diff-row that remains byte-identical\x1b[0m\n";
    const unchanged = try reflowDiffBlock(alloc, malformed, 16);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(malformed, unchanged);

    const unicode = "\x1b[38;5;252m  │ \x1b[38;5;77m2 +\x1b[38;5;252m 😀😀😀😀UNICODE_TAIL\x1b[0m\n";
    const narrow = try reflowDiffBlock(alloc, unicode, 16);
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "  │     UNICODE_") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "TAIL") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        if (display_width.visibleWidthIgnoringAnsi(line) == 0) continue;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 16);
    }
}

test "renderEntriesToBytes normalizes raw byte entry tails and inserts block gaps" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "first\n\n", .unknown_raw);
    try appendRawTestEntry(&entries, alloc, 2, "second\n", .unknown_raw);

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("first\n\nsecond\n", out);
}

test "rendered entry start line follows identity after raw block normalization" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendRawTestEntry(&entries, alloc, 1, "first\n\n", .unknown_raw);
    try appendRawTestEntry(
        &entries,
        alloc,
        2,
        "● Running command\x1b[0m\n",
        .tool_status,
    );

    try std.testing.expectEqual(
        @as(?usize, 2),
        try renderedEntryStartLine(alloc, entries.items, 2, 80, .{}),
    );

    var prepared = try renderEntriesForPreparation(alloc, entries.items, 80, .{}, .{ .target_entry_id = 2 });
    defer prepared.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, 2), prepared.target_entry_start_line);
    try std.testing.expectEqualStrings(
        "first\n\n● Running command\x1b[0m",
        prepared.bytes,
    );
}

fn expectPreparedFlow(entries: []const TranscriptEntry, expected: []const u8, boundary_blank_rows: u16) !void {
    const alloc = std.testing.allocator;
    var prepared = try renderEntriesForPreparation(alloc, entries, 80, .{}, .{});
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings(expected, prepared.bytes);
    try std.testing.expectEqual(boundary_blank_rows, prepared.trailing_boundary_blank_rows);
}

test "preparation flow separates final boundary blank rows from content" {
    const alloc = std.testing.allocator;
    var blank_tail: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&blank_tail, alloc);
    try appendRawTestEntry(&blank_tail, alloc, 1, "assistant text\n\n", .unknown_raw);
    try expectPreparedFlow(blank_tail.items, "assistant text", 1);

    var ansi_tail: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&ansi_tail, alloc);
    try appendAssistantTestEntry(&ansi_tail, alloc, 1, "assistant text\n  \x1b[0m");
    try expectPreparedFlow(ansi_tail.items, "  assistant text", 1);

    var interior_gaps: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&interior_gaps, alloc);
    try appendRawTestEntry(&interior_gaps, alloc, 1, "one\n", .command_output);
    try appendRawTestEntry(&interior_gaps, alloc, 2, "two\n", .command_output);
    try appendAssistantTestEntry(&interior_gaps, alloc, 3, "assistant after command");
    try expectPreparedFlow(interior_gaps.items, "one\ntwo\n\n  assistant after command", 0);

    try std.testing.expectEqual(@as(u16, 0), blockGapRowsBetween(.tool_status, .tool_status));
    try std.testing.expectEqual(@as(u16, 1), blockGapRowsBetween(.user_turn, .assistant_turn));
    try std.testing.expectEqual(@as(u16, 1), blockGapRowsBetween(.tool_status, .system_notice));
}

test "renderEntriesToBytes indents assistant prose after tool status, trims its leading newline, and reflows at paint-time cols" {
    const alloc = std.testing.allocator;
    const Source = struct { tool_status: ?[]const u8 = null, prose: []const u8 };
    const cases = [_]struct { source: Source, cols: u16, expected: []const u8 }{
        .{ .source = .{ .tool_status = "● tool status\n", .prose = "assistant response" }, .cols = 80, .expected = "● tool status\n\n  assistant response" },
        .{ .source = .{ .tool_status = "inspected\n", .prose = "\nassistant paragraph" }, .cols = 80, .expected = "inspected\n\n  assistant paragraph" },
        .{ .source = .{ .prose = "ab" }, .cols = 2, .expected = " a\n b" },
        .{ .source = .{ .prose = "abcdefghij" }, .cols = 80, .expected = "  abcdefghij" },
        .{ .source = .{ .prose = "abcdefghij" }, .cols = 5, .expected = "  abc\n  def\n  ghi\n  j" },
    };
    for (cases) |case| {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        if (case.source.tool_status) |status| try appendRawTestEntry(&entries, alloc, 1, status, .tool_status);
        try appendAssistantTestEntry(&entries, alloc, 2, case.source.prose);

        const out = try renderEntriesToBytes(alloc, entries.items, case.cols, .{});
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "renderEntriesToBytes keeps the assistant gutter outside bold prose across soft and hard breaks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, cols: u16, expected: []const u8 }{
        .{ .source = "\x1b[1mabcdef\x1b[22m", .cols = 5, .expected = "  \x1b[1mabc\x1b[0m\n  \x1b[1mdef\x1b[22m" },
        .{ .source = "\x1b[1mfirst\nsecond\x1b[22m", .cols = 20, .expected = "  \x1b[1mfirst\x1b[0m\n  \x1b[1msecond\x1b[22m" },
    };
    for (cases) |case| {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try appendAssistantTestEntry(&entries, alloc, 1, case.source);

        const out = try renderEntriesToBytes(alloc, entries.items, case.cols, .{});
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "renderEntriesToBytes preserves Setext heading styles through narrow wrapping" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(
        &entries,
        alloc,
        1,
        "\x1b[1m\x1b[4mSetext H1 heading that wraps across narrow terminal rows\x1b[24m\x1b[22m\n" ++
            "\x1b[1mSetext H2 heading that also wraps across narrow terminal rows\x1b[22m",
    );

    const out = try renderEntriesToBytes(alloc, entries.items, 18, .{});
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "  \x1b[1m\x1b[4m"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[24m\x1b[22m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1mSetext H2") != null);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(std.mem.startsWith(u8, line, "  "));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 18);
    }
}

test "renderEntriesToBytes keeps the assistant gutter outside an OSC 8 link" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(
        &entries,
        alloc,
        1,
        "\x1b]8;id=reirin-1;https://example.com\x1b\\\x1b[4mabcdef\x1b[24m\x1b]8;;\x1b\\",
    );

    const out = try renderEntriesToBytes(alloc, entries.items, 5, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "  \x1b[4m\x1b]8;id=reirin-1;https://example.com\x1b\\abc"));
    try std.testing.expect(std.mem.find(u8, out, "\x1b[0m\x1b]8;;\x1b\\\n  \x1b[4m\x1b]8;id=reirin-1") != null);
}

test "renderEntriesToBytes reflows an inline image label at narrow widths" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "![architecture diagram with a deliberately long label](https://example.com/diagram.png) trailing prose\n",
        &source,
    );

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    for ([_]u16{ 1, 2, 3, 32, 120 }) |cols| {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        try std.testing.expect(std.mem.indexOf(u8, out, "▧") != null);
        if (cols >= 32) try std.testing.expect(std.mem.indexOf(u8, out, "trailing prose") != null);
    }
}

test "renderEntriesToBytes keeps narrow dim-prefixed, CJK, and emoji prose within the gutter" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { source: []const u8, min_cols: u16, cjk_emoji: bool }{
        .{ .source = "\xe6\xbc\xa2\xf0\x9f\x98\x80\n", .min_cols = 1, .cjk_emoji = true },
        .{ .source = "\x1b[2m  \x1b[22malphabet", .min_cols = 1, .cjk_emoji = false },
        .{ .source = "\x1b[2m  \x1b[22m\xe6\xbc\xa2\xe5\xad\x97abcdef", .min_cols = 2, .cjk_emoji = false },
    };
    for (cases) |case| {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try appendAssistantTestEntry(&entries, alloc, 1, case.source);

        var cols: u16 = case.min_cols;
        while (cols <= 5) : (cols += 1) {
            const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
            defer alloc.free(out);

            var lines = std.mem.splitScalar(u8, out, '\n');
            while (lines.next()) |line| {
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
                if (!case.cjk_emoji and line.len > 0) {
                    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
                }
            }
            if (case.cjk_emoji) {
                const gutter_tail = if (cols >= 3) "\n  " else "\n ";
                try std.testing.expect(!std.mem.endsWith(u8, out, gutter_tail));
                if (cols <= 3) {
                    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "?"));
                    try std.testing.expect(std.mem.find(u8, out, "\xe6\xbc\xa2") == null);
                    try std.testing.expect(std.mem.find(u8, out, "\xf0\x9f\x98\x80") == null);
                }
            }
        }
    }
}

test "renderEntriesToBytes reflows parser-rendered lists and task lists at paint-time cols" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { markdown: []const u8, names: [3][]const u8, indents: [3][]const u8 }{
        .{
            .markdown = "- first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
                "1. second-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
                "  - third-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
            .names = .{ "first-", "second-", "third-" },
            .indents = .{ "\n    ", "\n     ", "\n      " },
        },
        .{
            .markdown = "- [ ] first-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
                "1. [x] completed-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n" ++
                "  - [X] nested-abcdefghijklmnopqrstuvwxyzabcdefghijklmnop\n",
            .names = .{ "first-", "completed-", "nested-" },
            .indents = .{ "\n    ", "\n       ", "\n      " },
        },
    };
    for (cases) |case| {
        var processor = assistant_presentation.MarkdownProcessor{};
        defer processor.deinit(alloc);
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(alloc);
        try processor.push(alloc, case.markdown, &source);
        try processor.flush(alloc, &source);

        var entries: std.ArrayList(TranscriptEntry) = .empty;
        defer deinitTestEntries(&entries, alloc);
        try appendAssistantTestEntry(&entries, alloc, 1, source.items);

        const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
        defer alloc.free(wide);
        const narrow = try renderEntriesToBytes(alloc, entries.items, 20, .{});
        defer alloc.free(narrow);

        var previous: usize = 0;
        for (case.names) |name| {
            const item = try std.fmt.allocPrint(alloc, "{s}abcdefghijklmnopqrstuvwxyz", .{name});
            defer alloc.free(item);
            try std.testing.expect(std.mem.find(u8, wide, item) != null);
            const at = std.mem.indexOf(u8, narrow, name).?;
            try std.testing.expect(at > previous);
            previous = at;
        }
        for (case.indents) |indent| try std.testing.expect(std.mem.find(u8, narrow, indent) != null);

        var lines = std.mem.splitScalar(u8, narrow, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 20);
        }
    }
}

test "renderEntriesToBytes preserves parser-rendered list paragraph indentation" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(alloc, "1. Heading\n   alpha beta gamma delta\n\n- Heading\n  alpha beta gamma delta\n", &source);
    try processor.flush(alloc, &source);
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);
    const narrow = try renderEntriesToBytes(alloc, entries.items, 18, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "     alpha beta\n     gamma delta") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "    alpha beta\n    gamma delta") != null);
}

test "renderEntriesToBytes avoids singleton intermediate task continuations" {
    const alloc = std.testing.allocator;
    var processor = assistant_presentation.MarkdownProcessor{};
    defer processor.deinit(alloc);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try processor.push(
        alloc,
        "  - [ ] nested observer task that wraps across a narrow terminal without losing its continuation indentation\n",
        &source,
    );
    try processor.flush(alloc, &source);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendAssistantTestEntry(&entries, alloc, 1, source.items);

    const rendered = try renderEntriesToBytes(alloc, entries.items, 32, .{});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\n      its continuation\n      indentation") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "\n      its\n      continuation indentation") == null);

    var lines = std.mem.splitScalar(u8, rendered, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 32);
    }
}

test "renderEntriesToBytes indents semantic table and code rows" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    const table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Name | Status |\n" ++
            "|------|--------|\n" ++
            "| api | Complete |\n",
    );
    try entries.append(alloc, .{ .assistant_table = .{ .id = 1, .table = table } });
    try entries.append(alloc, .{ .assistant_code_block = .{
        .id = 2,
        .block = .{
            .language = try alloc.dupe(u8, "zig"),
            .code = try alloc.dupe(u8, "const value = 1;"),
        },
    } });

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    const border = shared_theme.reirin_dark.divider_style;
    // The header row, then its underline, both inside the gutter.
    try std.testing.expect(std.mem.startsWith(u8, out, "  \x1b[1mName"));
    try std.testing.expect(std.mem.find(u8, out, "\n  " ++ border ++ "────  ────────") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n  api   Complete\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n\n    ") != null);
    try std.testing.expect(std.mem.find(u8, out, shared_theme.roleStyle(.muted)) != null);
    try std.testing.expect(std.mem.find(u8, out, "zig") != null);
    try std.testing.expect(std.mem.find(u8, out, "\n  " ++ border ++ "│") != null);

    for (1..6) |width| {
        const cols: u16 = @intCast(width);
        const narrow = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(narrow);
        var lines = std.mem.splitScalar(u8, narrow, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        }
        const gutter_tail = if (cols >= 3) "\n  " else "\n ";
        try std.testing.expect(!std.mem.endsWith(u8, narrow, gutter_tail));
    }
}

fn checkEntryRenderAllocationFailures(alloc: Allocator, language: []const u8, code: []const u8) !void {
    const base = std.testing.allocator;
    var entry = TranscriptEntry{ .assistant_code_block = .{
        .id = 1,
        .block = .{
            .language = try base.dupe(u8, language),
            .code = try base.dupe(u8, code),
        },
    } };
    defer entry.deinit(base);

    const block = try renderEntryToBlock(alloc, entry, 80, .{});
    defer block.deinit(alloc);
}

fn checkTableRenderAllocationFailures(alloc: Allocator) !void {
    const base = std.testing.allocator;
    var entry = TranscriptEntry{ .assistant_table = .{
        .id = 1,
        .table = try assistant_presentation.parseTablePayload(
            base,
            "| Name | Status |\n" ++
                "|------|--------|\n" ++
                "| api | Complete |\n",
        ),
    } };
    defer entry.deinit(base);

    const block = try renderEntryToBlock(alloc, entry, 80, .{});
    defer block.deinit(alloc);
}

test "renderEntryToBlock frees all highlighted code, mermaid, and table allocation failures" {
    const cases = [_]struct { language: []const u8, code: []const u8 }{
        .{ .language = "zig", .code = "const value = \"ready\"; // highlighted\n" },
        .{ .language = "mermaid", .code = "flowchart LR\nA[Start] -->|next| B[Finish]" },
    };
    for (cases) |case| {
        try std.testing.checkAllAllocationFailures(
            std.testing.allocator,
            checkEntryRenderAllocationFailures,
            .{ case.language, case.code },
        );
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkTableRenderAllocationFailures, .{});
}

test "renderTableForTranscript reasserts bold after an inline strong header span" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| prefix __strong__ suffix |\n" ++
            "|------|\n" ++
            "| value |\n",
    );
    defer table.deinit(alloc);

    const out = try renderTableForTranscript(alloc, table, 80);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(
        u8,
        out,
        "\x1b[1mprefix \x1b[1mstrong\x1b[22m\x1b[1m suffix\x1b[22m",
    ) != null);
}

const table_layout_fixture =
    "| 文件 | 变更 | 内容 | 验证 |\n" ++
    "|---|---|---|---|\n" ++
    "| calc.py | 新增 | sub(a, b) 返回 a - b | 被 test_sub 调用 |\n" ++
    "| test_calc.py | 新建 | test_add；test_sub 参数化 4 组：5-3、3-5、0-0、-4-(-6) | pytest -q → 5 passed in 0.01s |\n";

/// The widest row of `rendered`, after checking every row stays within `limit`.
fn expectTableRowsWithin(rendered: []const u8, limit: usize) !usize {
    var widest: usize = 0;
    var lines = std.mem.splitScalar(u8, rendered, '\n');
    while (lines.next()) |line| {
        const width = display_width.visibleWidthIgnoringAnsi(line);
        try std.testing.expect(width <= limit);
        widest = @max(widest, width);
    }
    return widest;
}

/// `bytes` without SGR or OSC sequences. Caller owns the result.
fn plainTestText(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(bytes, index);
            continue;
        }
        try out.append(alloc, bytes[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

test "table layout water-fills widest columns and preserves natural short columns" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, table_layout_fixture);
    defer table.deinit(alloc);
    var natural = [_]usize{ 0, 0, 0, 0 };
    for (table.rows) |row| for (row.cells, 0..) |cell, col| {
        natural[col] = @max(natural[col], display_width.visibleWidthIgnoringAnsi(cell));
    };
    const gaps = tableGapCells(natural.len);
    const full_width = sumWidths(&natural) + gaps;
    var exact = natural;
    try std.testing.expect(fitTableWidths(table, &exact, full_width));
    try std.testing.expectEqualSlices(usize, &natural, &exact);
    var one_over = natural;
    try std.testing.expect(fitTableWidths(table, &one_over, full_width - 1));
    try std.testing.expectEqual(natural[0], one_over[0]);
    try std.testing.expectEqual(natural[1], one_over[1]);
    try std.testing.expectEqual(natural[2] - 1, one_over[2]);
    try std.testing.expectEqual(natural[3], one_over[3]);
    var minimum = natural;
    const minimum_width = cappedTableWidths(table, &natural, 0) + gaps;
    try std.testing.expect(fitTableWidths(table, &minimum, minimum_width));
    try std.testing.expectEqual(minimum_width, sumWidths(&minimum) + gaps);
    minimum = natural;
    try std.testing.expect(!fitTableWidths(table, &minimum, minimum_width - 1));
}

test "small table draws one header rule and no rule between data rows" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(
        alloc,
        "| Attempt | Before | After |\n| --- | ---: | ---: |\n| 1 | 200 ms | 200 ms |\n| 4 | 6400 ms | 1600 ms |\n",
    );
    defer table.deinit(alloc);
    const rendered = try renderTableForTranscript(alloc, table, 58);
    defer alloc.free(rendered);
    const plain = try plainTestText(alloc, rendered);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(
        "Attempt   Before    After\n" ++
            "───────  ───────  ───────\n" ++
            "1         200 ms   200 ms\n" ++
            "4        6400 ms  1600 ms\n",
        plain,
    );
}

test "table layout wraps a medium grid and falls back to aligned records" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, table_layout_fixture);
    defer table.deinit(alloc);
    var natural: usize = tableGapCells(table.column_count);
    for (0..table.column_count) |col| {
        var width: usize = 0;
        for (table.rows) |row| width = @max(width, display_width.visibleWidthIgnoringAnsi(row.cells[col]));
        natural += width;
    }
    for ([_]u16{ 170, 110, 108, 60, 58, 40, 30, 20 }) |cols| {
        const rendered = try renderTableForTranscript(alloc, table, cols);
        defer alloc.free(rendered);
        const widest = try expectTableRowsWithin(rendered, cols);
        const plain = try plainTestText(alloc, rendered);
        defer alloc.free(plain);
        const first_row = plain[0 .. std.mem.findScalar(u8, plain, '\n') orelse plain.len];
        if (cols >= 58) {
            // Every header stays on the first row above one underline.
            try std.testing.expect(std.mem.find(u8, first_row, "文件") != null);
            try std.testing.expect(std.mem.find(u8, first_row, "验证") != null);
            try std.testing.expect(std.mem.find(u8, plain, "test_calc.py") != null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "─\n"));
            // The second column starts in the same display column on the
            // header row and on each data row.
            var rows = std.mem.splitScalar(u8, plain, '\n');
            const header_row = rows.next().?;
            const second_col = display_width.visibleWidth(header_row[0..std.mem.find(u8, header_row, "变更").?]);
            for ([_][]const u8{ "新增", "新建" }) |value| {
                const start = std.mem.find(u8, plain, value).?;
                const line_start = (std.mem.findScalarLast(u8, plain[0..start], '\n') orelse 0) + 1;
                try std.testing.expectEqual(second_col, display_width.visibleWidth(plain[line_start..start]));
            }
            if (cols >= natural) {
                try std.testing.expectEqual(natural, widest);
                try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, plain, "\n"));
            } else {
                // Wrapped data rows are set apart by a blank row.
                try std.testing.expect(std.mem.find(u8, plain, "\n\n") != null);
            }
        } else {
            try std.testing.expect(std.mem.find(u8, plain, "─") == null);
            try std.testing.expect(std.mem.find(u8, plain, "文件  calc.py\n") != null);
            try std.testing.expect(std.mem.find(u8, plain, "文件  test_calc.py\n") != null);
            try std.testing.expect(std.mem.find(u8, plain, "文件:") == null);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "\n\n"));
        }
    }
}

test "table records hang values after aligned labels and CJK grid cells keep kinsoku and graphemes" {
    const alloc = std.testing.allocator;
    var vertical = try assistant_presentation.parseTablePayload(
        alloc,
        "| Label | Other |\n|---|---|\n| alpha beta gamma delta | long enough to require vertical layout |\n",
    );
    defer vertical.deinit(alloc);
    const vertical_out = try renderTableForTranscript(alloc, vertical, 25);
    defer alloc.free(vertical_out);
    _ = try expectTableRowsWithin(vertical_out, 25);
    const vertical_plain = try plainTestText(alloc, vertical_out);
    defer alloc.free(vertical_plain);
    try std.testing.expectEqualStrings(
        "Label  alpha beta gamma\n" ++
            "       delta\n" ++
            "Other  long enough to\n" ++
            "       require vertical\n" ++
            "       layout\n",
        vertical_plain,
    );

    var cjk = try assistant_presentation.parseTablePayload(
        alloc,
        "| CJK | ID |\n|---|---|\n| 中文测试中文测试，后续（说明）混合 ASCII words和中文👩‍💻é结束 | 7 |\n",
    );
    defer cjk.deinit(alloc);
    const cjk_out = try renderTableForTranscript(alloc, cjk, 25);
    defer alloc.free(cjk_out);
    _ = try expectTableRowsWithin(cjk_out, 25);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cjk_out));
    try std.testing.expect(std.mem.find(u8, cjk_out, "👩‍💻") != null);
    try std.testing.expect(std.mem.find(u8, cjk_out, "é") != null);
    try std.testing.expect(std.mem.find(u8, cjk_out, " ，") == null);
    try std.testing.expect(std.mem.find(u8, cjk_out, " ）") == null);
    try std.testing.expect(std.mem.find(u8, cjk_out, "（ ") == null);
    try std.testing.expect(std.mem.find(u8, cjk_out, "ASCII") != null);
    try std.testing.expect(std.mem.find(u8, cjk_out, "words") != null);
    // The ID column stays aligned beside the wrapped CJK column.
    const cjk_plain = try plainTestText(alloc, cjk_out);
    defer alloc.free(cjk_plain);
    var rows = std.mem.splitScalar(u8, cjk_plain, '\n');
    const header = rows.next().?;
    _ = rows.next();
    const first = rows.next().?;
    try std.testing.expectEqual(
        display_width.visibleWidth(header[0..std.mem.find(u8, header, "ID").?]),
        display_width.visibleWidth(first[0..std.mem.findScalar(u8, first, '7').?]),
    );
}

test "table layout tiny widths stay within the width without partial glyphs" {
    const alloc = std.testing.allocator;
    var table = try assistant_presentation.parseTablePayload(alloc, "| 中文 |\n|---|\n| 👩‍💻 |\n");
    defer table.deinit(alloc);
    for (0..5) |width| {
        const rendered = try renderTableForTranscript(alloc, table, @intCast(width));
        defer alloc.free(rendered);
        try std.testing.expect(std.unicode.utf8ValidateSlice(rendered));
        for ([_][]const u8{ "│", "┌", "┐", "└", "┘" }) |border| {
            try std.testing.expect(std.mem.find(u8, rendered, border) == null);
        }
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }
}

test "Unicode display units stay whole in narrow tables and become one marker when they cannot fit" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\u{2600}\u{FE0F}",
        "\u{231A}\u{FE0E}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F1FA}\u{1F1F8}",
        "#\u{FE0F}\u{20E3}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "\u{1F469}\u{200D}\u{1F4BB}",
    };

    for (sequences) |sequence| {
        const source = try std.fmt.allocPrint(alloc, "| S |\n|---|\n| {s} |\n", .{sequence});
        defer alloc.free(source);
        var table = try assistant_presentation.parseTablePayload(alloc, source);
        defer table.deinit(alloc);

        for ([_]u16{ 5, 1 }) |cols| {
            const out = try renderTableForTranscript(alloc, table, cols);
            defer alloc.free(out);
            try std.testing.expect(std.unicode.utf8ValidateSlice(out));
            const fits = display_width.visibleWidth(sequence) <= cols;
            try std.testing.expectEqual(fits, std.mem.find(u8, out, sequence) != null);
            try std.testing.expectEqual(!fits, std.mem.find(u8, out, "?") != null);
            var lines = std.mem.splitScalar(u8, out, '\n');
            while (lines.next()) |line| {
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            }
        }
    }
}

test "renderEntriesToBytes keeps semantic code as its own assistant entry" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    try appendAssistantTestEntry(&entries, alloc, 1, "Before code.\n");
    const block = assistant_presentation.CodeBlockPayload{
        .language = try alloc.dupe(u8, "zig"),
        .code = try alloc.dupe(u8, "  const value = 1;\n"),
    };
    try entries.append(alloc, .{ .assistant_code_block = .{ .id = 2, .block = block } });
    try appendAssistantTestEntry(&entries, alloc, 3, "After code.\n");

    const out = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Before code.").? < std.mem.indexOf(u8, out, "const").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "const").? < std.mem.indexOf(u8, out, "After code.").?);
    try std.testing.expect(std.mem.find(u8, out, "zig") != null);
    try std.testing.expect(std.mem.find(u8, out, "│") != null);
    try std.testing.expect(std.mem.find(u8, out, "─") == null);

    const narrow = try renderEntriesToBytes(alloc, entries.items, 6, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "┌") == null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 6);
    }
}

test "renderEntriesToBytes preserves selected skill token spans through user card reflow" {
    const alloc = std.testing.allocator;
    user_message_card.applyTheme(shared_theme.reirin_dark, null);
    defer user_message_card.setStyle(false, null);
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);

    const text = "raw $review then $review after";
    const text_dup = try alloc.dupe(u8, text);
    var handed_off = false;
    errdefer if (!handed_off) alloc.free(text_dup);
    const images = try alloc.alloc(types.ImageAttachment, 0);
    errdefer if (!handed_off) alloc.free(images);
    const skill_tokens = try alloc.alloc(input_visual_layout.SkillTokenSpan, 1);
    errdefer if (!handed_off) alloc.free(skill_tokens);
    const token_name = try alloc.dupe(u8, "review");
    errdefer if (!handed_off) alloc.free(token_name);
    const token_path = try alloc.dupe(u8, "/tmp/review");
    errdefer if (!handed_off) alloc.free(token_path);
    skill_tokens[0] = .{
        .raw_start = "raw $review then ".len,
        .raw_end = "raw $review then $review".len,
        .name = token_name,
        .path = token_path,
    };
    try entries.append(alloc, .{ .user_turn = .{
        .id = 1,
        .turn = .{ .text = text_dup, .images = images },
        .skill_tokens = skill_tokens,
    } });
    handed_off = true;

    const wide = try renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    const narrow = try renderEntriesToBytes(alloc, entries.items, 24, .{});
    defer alloc.free(narrow);

    try std.testing.expect(std.mem.find(u8, wide, "$review then ") != null);
    const styled_skill = shared_theme.reirin_dark.user_card_accent_style ++ "review";
    try std.testing.expect(std.mem.find(u8, wide, styled_skill) != null);
    try std.testing.expect(std.mem.find(u8, wide, "$review then $review") == null);
    try std.testing.expect(std.mem.find(u8, narrow, "$review") != null);
    try std.testing.expect(std.mem.find(u8, narrow, styled_skill) != null);
}

test "renderEntriesToBytes keeps current user rails scoped through reflow" {
    const alloc = std.testing.allocator;
    user_message_card.setStyle(false, null);
    user_message_card.setStyle(false, .{ .r = 20, .g = 80, .b = 140 });
    defer user_message_card.setStyle(false, null);
    var sample = try vt_emulator.Grid.init(alloc, 1, 1);
    defer sample.deinit();
    try sample.feed(user_message_card.promptMarkerStyle());
    try sample.feed("x");
    const marker_fg = sample.cellAt(1, 1).?.style.fg;

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    defer deinitTestEntries(&entries, alloc);
    try appendUserTestEntry(&entries, alloc, 1, "this submitted prompt should wrap at narrow widths");
    try appendRawTestEntry(&entries, alloc, 2, "Z", .unknown_raw);

    for ([_]u16{ 80, 30 }) |cols| {
        const out = try renderEntriesToBytes(alloc, entries.items, cols, .{});
        defer alloc.free(out);
        var grid = try vt_emulator.Grid.init(alloc, cols, 12);
        defer grid.deinit();
        try grid.feed(out);

        var prompt_found = false;
        var following_entry_found = false;
        var row: u16 = 1;
        while (row <= grid.rows) : (row += 1) {
            var col: u16 = 1;
            while (col <= grid.cols) : (col += 1) {
                const cell = grid.cellAt(row, col).?;
                if (cell.codepoint == '│' and col == 1) {
                    prompt_found = true;
                    try std.testing.expect(cell.style.bg.eql(.default));
                    // The quiet tertiary rail: never the bright primary tone.
                    try std.testing.expect(cell.style.fg.eql(marker_fg));
                    try std.testing.expect(!cell.style.flags.bold);
                }
                if (cell.codepoint == 'Z') {
                    following_entry_found = true;
                    try std.testing.expect(cell.style.bg.eql(.default));
                    try std.testing.expect(cell.style.fg.eql(.default));
                }
            }
        }
        try std.testing.expect(prompt_found);
        try std.testing.expect(following_entry_found);
    }
}

test "CJK notices fill narrow rows and respect the prose measure" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 20, 40, 170 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "", .tone = .information, .body = .{ .literal = "中文测试中文测试中文测试，继续测试。" ** 8 } }, .{}, cols);
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| {
            const width = display_width.visibleWidthIgnoringAnsi(line);
            try std.testing.expect(width <= @min(@as(usize, cols), assistant_wrap.readable_measure_cells + 2));
            const content = std.mem.trimStart(u8, line, " ");
            try std.testing.expect(!std.mem.startsWith(u8, content, "，"));
            try std.testing.expect(!std.mem.startsWith(u8, content, "。"));
        }
    }
}

test "semantic notice catalog body renders in the transcript locale at paint" {
    const alloc = std.testing.allocator;
    const notice: types.SemanticNotice = .{
        .topic = "",
        .tone = .information,
        .body = localized_text.text(.ui_approval, "question_other"),
    };
    for (std.meta.tags(i18n.Locale)) |locale| {
        const rendered = try renderSemanticNotice(alloc, notice, .{ .locale = locale }, 80);
        defer alloc.free(rendered);
        const expected = try std.fmt.allocPrint(alloc, "i {s}", .{i18n.ui_approval.text(locale, .question_other)});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rendered);
    }
    try std.testing.expect(noticeBodyIsEmpty(.{ .literal = "" }));
    try std.testing.expect(!noticeBodyIsEmpty(notice.body));
}

test "notices without a leading newline keep the uniform two-cell continuation indent" {
    const alloc = std.testing.allocator;
    const body = "model alpha  provider fake  endpoint http://127.0.0.1:40861/v1/a/rather/long/path\nsecond line  with  double  spaces that wraps past the edge of a narrow row";
    for ([_]u16{ 120, 60 }) |cols| {
        const rendered = try renderSemanticNotice(alloc, .{ .topic = "status", .tone = .neutral, .body = .{ .literal = body } }, .{}, cols);
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        _ = lines.next();
        // Every continuation keeps the uniform two-cell indent.
        while (lines.next()) |line| {
            try std.testing.expect(std.mem.startsWith(u8, line, "  "));
            try std.testing.expect(!std.mem.startsWith(u8, line, "   "));
        }
    }
}

test "row block notices hang wrapped values under their value column" {
    const alloc = std.testing.allocator;
    const body = "\nTools      28  read_file, glob_files, grep_files, edit_file, write_file, shell\n" ++
        "工作区     /data/projects/acme-service/checkouts/review-kRWzQc-01/workspace\n" ++
        "usage: /permissions [ask|auto]\n" ++
        "       /permissions remember <allow|deny> <tool-name> <arguments-json>\n";
    const rendered = try renderSemanticNotice(alloc, .{ .topic = "status", .tone = .neutral, .body = .{ .literal = body } }, .{}, 60);
    defer alloc.free(rendered);
    var lines = std.mem.splitScalar(u8, rendered, '\n');
    try std.testing.expectEqualStrings("* status:", std.mem.trimEnd(u8, lines.next().?, " "));
    var current: enum { tools, workspace, usage, remember } = .tools;
    var continuations: usize = 0;
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 60);
        const lead = line.len - std.mem.trimStart(u8, line, " ").len;
        if (std.mem.startsWith(u8, line, "  Tools")) current = .tools else if (std.mem.startsWith(u8, line, "  工作区")) {
            current = .workspace;
            // No break opportunity: the path starts on its label's row.
            try std.testing.expect(std.mem.find(u8, line, "/data") != null);
        } else if (std.mem.startsWith(u8, line, "  usage:")) current = .usage else if (std.mem.startsWith(u8, line, "         /permissions")) current = .remember else {
            continuations += 1;
            // Tools hangs at 2 + 11; the CJK label column is measured in
            // cells (2 + 11); an indented line hangs at its own text (2 + 7).
            const expected: usize = switch (current) {
                .tools, .workspace => 13,
                .usage => 2,
                .remember => 9,
            };
            try std.testing.expectEqual(expected, lead);
        }
    }
    try std.testing.expect(continuations >= 3);
}

test "structured rows notices render like the newline-led row block" {
    const alloc = std.testing.allocator;
    const rows = [_]localized_text.Row{
        .{ .label = .{ .literal = "Tools" }, .value = .{ .literal = "28  read_file, glob_files, grep_files, edit_file, write_file, shell" } },
        .{ .label = .{ .literal = "Model" }, .value = .{ .literal = "local-model" } },
    };
    const structured = try renderSemanticNotice(alloc, .{ .topic = "status", .tone = .neutral, .body = .{ .rows = &rows } }, .{}, 60);
    defer alloc.free(structured);
    const text = try renderSemanticNotice(alloc, .{ .topic = "status", .tone = .neutral, .body = .{ .literal = "\nTools  28  read_file, glob_files, grep_files, edit_file, write_file, shell\nModel  local-model\n" } }, .{}, 60);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(text, structured);
    try std.testing.expect(!noticeBodyIsEmpty(.{ .rows = &rows }));
    try std.testing.expect(noticeBodyIsEmpty(.{ .rows = &.{} }));
    try std.testing.expect(noticeBodyRetainedBytes(.{ .rows = &rows }) > 0);
}

test "row block values too far right fall back to the plain indent" {
    const alloc = std.testing.allocator;
    const body = "\nAn unusually long label for a row  a value that has to wrap at a narrow width\n";
    const rendered = try renderSemanticNotice(alloc, .{ .topic = "status", .tone = .neutral, .body = .{ .literal = body } }, .{}, 48);
    defer alloc.free(rendered);
    var lines = std.mem.splitScalar(u8, rendered, '\n');
    _ = lines.next();
    _ = lines.next();
    while (lines.next()) |line| {
        const lead = line.len - std.mem.trimStart(u8, line, " ").len;
        try std.testing.expectEqual(@as(usize, 2), lead);
    }
}
