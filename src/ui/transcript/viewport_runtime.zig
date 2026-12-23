// Host contract:
// - fields: entries, transcript, layout, cursor_row, cursor_col, viewport_top_row,
//   owned_top_row, pending_scroll_compact,
//   min_visible_viewport_rows, reflow_clear_guard_rows, viewport_clear_pending,
//   resize_history_row_delta,
//   has_painted_transcript,
//   last_viewport_selection, last_visible_transcript_*,
//   replaceable_row, extra_input_rows, footer_reserved_base_rows
// - methods: invalidateTranscriptAnchor, recordFrameInvalidation
// This module owns viewport anchoring and footer-gap coordination helpers.

const telemetry = @import("../../core/telemetry/telemetry.zig");
const types = @import("../../core/shared/types.zig");
const render_engine = @import("../render_engine.zig");

const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;

const TranscriptBlockKind = transcript_blocks.TranscriptBlockKind;
const blockKindForRawClass = transcript_blocks.blockKindForRawClass;
const default_block_gap_policy = transcript_blocks.default_block_gap_policy;
const trimBlockTail = transcript_blocks.trimBlockTail;

fn idleFooterGapAppliesTo(kind: ?TranscriptBlockKind) bool {
    return transcript_blocks.footerBoundaryGapRowsForTail(kind) > 0;
}

pub fn initViewport(self: anytype, metrics: *Metrics, requested_start_row: u16) !void {
    try self.initViewportWithReservedRows(metrics, requested_start_row, 0);
}

pub fn initViewportWithReservedRows(self: anytype, metrics: *Metrics, requested_start_row: u16, min_body_rows: u16) !void {
    _ = metrics;
    self.min_visible_viewport_rows = min_body_rows;

    var start_row = requested_start_row;
    if (start_row < 1) start_row = 1;
    if (start_row > self.layout.rows) start_row = self.layout.rows;

    const reserve_rows = @min(min_body_rows, self.layout.content_bottom);
    const max_start_row = @max(@as(u16, 1), if (reserve_rows > 0)
        self.layout.content_bottom - reserve_rows + 1
    else
        self.layout.content_bottom);
    telemetry.log(.debug, "render", .{}, "initViewport requested={d} clamped={d} reserve_rows={d} target_start={d} layout={d}x{d} content_bottom={d} has_painted={s}", .{ requested_start_row, start_row, reserve_rows, max_start_row, self.layout.cols, self.layout.rows, self.layout.content_bottom, if (self.has_painted_transcript) "true" else "false" });
    if (start_row > max_start_row) {
        telemetry.log(.debug, "render", .{}, "initViewport clamp_to_frame start={d} target={d}", .{ start_row, max_start_row });
        start_row = max_start_row;
    }

    self.cursor_row = start_row;
    self.cursor_col = 1;
    self.viewport_top_row = start_row;
    self.owned_top_row = start_row;
    self.pending_scroll_compact = false;
    self.invalidateTranscriptAnchor("init_viewport_frame_reanchor");
    self.markTranscriptDirty();
    try recordViewportInvalidation(self, .viewport_reanchor, start_row, self.layout.rows);
    telemetry.log(.debug, "frame_plan", .{}, "init_viewport_frame_deferred start={d} rows={d}", .{ start_row, self.layout.rows });
    telemetry.log(.debug, "render", .{}, "initViewport exit viewport_top={d} cursor={d},{d} has_painted={s}", .{ self.viewport_top_row, self.cursor_row, self.cursor_col, if (self.has_painted_transcript) "true" else "false" });
}

pub fn reserveVisibleViewportRows(self: anytype, min_body_rows: u16) !void {
    if (min_body_rows == 0 or self.layout.content_bottom == 0) return;

    const reserve_rows = @min(min_body_rows, self.layout.content_bottom);

    const desired_top = self.layout.content_bottom - reserve_rows + 1;
    const target_top = @max(desired_top, self.owned_top_row);
    if (self.viewport_top_row <= target_top) return;

    const scroll_rows = self.viewport_top_row - target_top;
    self.reflow_clear_guard_rows = @max(self.reflow_clear_guard_rows, 1);
    self.viewport_clear_pending = true;
    telemetry.log(.debug, "render", .{}, "viewport reserve_resize_reanchor rows={d} from={d} to={d} reserve_rows={d} owned_top={d} layout={d}x{d} content_bottom={d}", .{ scroll_rows, self.viewport_top_row, target_top, reserve_rows, self.owned_top_row, self.layout.cols, self.layout.rows, self.layout.content_bottom });
    self.viewport_top_row = target_top;
    try self.recordFrameInvalidation(.{
        .reason = .viewport_reanchor,
        .top = target_top,
        .bottom = self.layout.rows,
    });
}

fn recordViewportInvalidation(
    self: anytype,
    reason: render_engine.paint_plan.FrameInvalidationReason,
    top: u16,
    bottom: u16,
) !void {
    try self.recordFrameInvalidation(.{ .reason = reason, .top = top, .bottom = bottom });
}

pub fn transientAssistantGapRows(self: anytype) u16 {
    var index = self.entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = self.entries.items[index];
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        switch (entry) {
            .raw_bytes => |e| {
                if (trimBlockTail(e.bytes).len == 0) continue;
                const kind = blockKindForRawClass(e.class);
                if (kind == .tool_status) return default_block_gap_policy.default_gap_rows;
                return default_block_gap_policy.gapBetween(kind, .assistant_turn);
            },
            .user_turn => return default_block_gap_policy.gapBetween(.user_turn, .assistant_turn),
            .assistant_turn => |e| {
                if (e.segments.text.items.len == 0) continue;
                return default_block_gap_policy.default_gap_rows;
            },
            .assistant_table => return default_block_gap_policy.default_gap_rows,
            .assistant_code_block => return default_block_gap_policy.default_gap_rows,
            .assistant_thematic_rule => return default_block_gap_policy.default_gap_rows,
            .turn_outline, .visual_card => return default_block_gap_policy.gapBetween(transcript_blocks.blockKindForEntry(entry), .assistant_turn),
            .semantic_notice => |e| return default_block_gap_policy.gapBetween(
                transcript_blocks.blockKindForNoticeTone(e.tone),
                .assistant_turn,
            ),
        }
    }
    return 0;
}

pub fn idleFooterGapOffset(self: anytype) u16 {
    if (self.last_visible_transcript_last_row == 0) return 0;
    if (!idleFooterGapAppliesTo(self.last_visible_transcript_tail_kind)) return 0;
    return footerGapOffsetForVisibleTail(self);
}

fn footerGapOffsetForVisibleTail(self: anytype) u16 {
    const base_top = self.footerTopRowForExtra(self.extra_input_rows);
    if (self.last_visible_transcript_last_row_blank) {
        return if (@as(u32, base_top) <= @as(u32, self.last_visible_transcript_last_row)) 1 else 0;
    }
    const adjacent_top: u32 = @as(u32, self.last_visible_transcript_last_row) + 1;
    return if (@as(u32, base_top) <= adjacent_top) 1 else 0;
}

pub fn footerTopRowForExtra(self: anytype, extra: u16) u16 {
    const max_top: u16 = if (@as(u32, self.layout.rows) > @as(u32, self.footer_reserved_base_rows) + extra)
        @intCast(@as(u32, self.layout.rows) - @as(u32, self.footer_reserved_base_rows) - extra)
    else
        1;
    const after_content: u16 = if (self.cursor_col > 1)
        @min(self.cursor_row +| 1, max_top)
    else
        self.cursor_row;
    return @min(after_content, max_top);
}
