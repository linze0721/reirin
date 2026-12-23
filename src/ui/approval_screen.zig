const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const diff_mod = @import("../core/output/diff.zig");
const input_action = @import("../core/input/input_action.zig");
const display_width = @import("../core/shared/display_width.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const shared_theme = @import("../core/shared/theme.zig");
const types = @import("../core/shared/types.zig");
const approval_readiness = @import("footer/approval_readiness.zig");
const approval_ui = @import("footer/approval_ui.zig");
const interaction_state = @import("footer/interaction_state.zig");
const paper = @import("footer/paper.zig");
const approval_prompt = @import("../core/permissions/approval_prompt.zig");
const surface_frame = @import("footer/surface_frame.zig");
const render_request = @import("render_request.zig");
const transcript_blocks = @import("render_engine/transcript_blocks.zig");
const vt_emulator = @import("../core/terminal/engine.zig");
const transcript_painter = @import("transcript/painter.zig");
const ui_render = @import("render.zig");
const i18n = @import("../core/i18n/i18n.zig");
const selection_motion = @import("footer/selection_motion.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const skipVisualRowsInLine = transcript_blocks.skipVisualRowsInLine;
const visualRowsForLine = transcript_blocks.visualRowsForLine;

const file_screen_min_rows: u16 = 8;
const file_screen_spaced_controls_min_rows: u16 = 15;
/// Document rows the review keeps before it spends rows on the gap, rules
/// and top rule.
const min_review_document_rows: u16 = 3;
const review_line_number_min_width: usize = 5;
const document_scroll_wheel_rows: i32 = 3;
const transcript_review_separator_rows: usize = 2;
const progressive_transcript_entry_threshold: usize = 128;
const progressive_transcript_byte_threshold: usize = 32 * 1024;
const progressive_review_row_threshold: usize = 512;
const transcript_layout_checkpoint_lines: usize = 64;

pub const Paint = struct {
    bytes: []u8,
    file_identity_visible: bool,
    all_decision_controls_visible: bool,
    changed_or_notice_visible: bool,
    document_scrollable: bool,
    needs_full_file_projection: bool,

    pub fn deinit(self: Paint, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
    }
};

pub const TranscriptDocumentPlan = union(enum) {
    none,
    progressive: bool,
    projected,
};

pub const TranscriptDocument = union(enum) {
    none,
    progressive: bool,
    projected: []const u8,
};

const ReviewPaintResult = struct {
    changed_or_notice_visible: bool,
    painted_rows: u16,
};

const FileDocumentWindow = struct {
    start: usize,
    end: usize,
};

const TranscriptLayoutCheckpoint = struct {
    byte_start: usize,
    visual_start: usize,
};

const TranscriptDocumentLayout = struct {
    checkpoints: []TranscriptLayoutCheckpoint,
    total_rows: usize,

    fn init(alloc: Allocator, bytes: []const u8, width: u16) !TranscriptDocumentLayout {
        var checkpoints: std.ArrayList(TranscriptLayoutCheckpoint) = .empty;
        errdefer checkpoints.deinit(alloc);
        const physical_lines = std.mem.count(u8, bytes, "\n") +
            @intFromBool(bytes.len > 0 and bytes[bytes.len - 1] != '\n');
        try checkpoints.ensureTotalCapacity(
            alloc,
            (physical_lines +| transcript_layout_checkpoint_lines - 1) /
                transcript_layout_checkpoint_lines,
        );

        var line_start: usize = 0;
        var visual_start: usize = 0;
        var line_index: usize = 0;
        while (line_start < bytes.len) {
            if (line_index % transcript_layout_checkpoint_lines == 0) {
                checkpoints.appendAssumeCapacity(.{
                    .byte_start = line_start,
                    .visual_start = visual_start,
                });
            }
            const relative_newline = std.mem.findScalar(u8, bytes[line_start..], '\n');
            const line_end = if (relative_newline) |offset| line_start + offset else bytes.len;
            visual_start += visualRowsForLine(bytes[line_start..line_end], width);
            line_index += 1;
            if (relative_newline == null) break;
            line_start = line_end + 1;
        }
        return .{
            .checkpoints = try checkpoints.toOwnedSlice(alloc),
            .total_rows = visual_start,
        };
    }

    fn deinit(self: TranscriptDocumentLayout, alloc: Allocator) void {
        mem_utils.free(alloc, self.checkpoints);
    }

    fn checkpointForVisualRow(self: TranscriptDocumentLayout, visual_row: usize) usize {
        std.debug.assert(self.checkpoints.len > 0);
        var low: usize = 0;
        var high = self.checkpoints.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.checkpoints[middle].visual_start <= visual_row) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low -| 1;
    }
};

const FileDocumentLayout = struct {
    transcript_rows: usize,
    heading_start: usize,
    review_start: usize,
    chrome_start: usize,
    document_rows: usize,
    start_row: u16,
    visible_rows: u16,
    width: u16,

    fn maxScrollRows(self: FileDocumentLayout) usize {
        return self.document_rows -| @as(usize, self.visible_rows);
    }

    fn visibleWindow(self: FileDocumentLayout, scroll_rows: usize) FileDocumentWindow {
        const tail_start = self.document_rows -| @as(usize, self.visible_rows);
        const start = tail_start -| scroll_rows;
        return .{
            .start = start,
            .end = @min(self.document_rows, start + @as(usize, self.visible_rows)),
        };
    }
};

const FileScreenLayout = struct {
    document_start_row: u16,
    document_rows: u16,
    chrome_rows: []const FileApprovalChromeRow,
};

const ReviewLayout = struct {
    top_rule: bool = false,
    header_rows: u16 = 0,
    detail_rows: u16 = 0,
    document_rows: u16 = 0,
    gap: bool = false,
    choice_rows: u16 = 0,
    bottom_rule: bool = false,
    hint: bool = false,
};

const FileApprovalChromeRow = union(enum) {
    spacer,
    dotted_divider,
    row: approval_ui.FileApprovalScreenRowKind,
};

// The title and file path open the review above the diff (see
// `review_heading_rows`); the chrome below the diff repeats the path next to
// the question so the file stays identified beside the choices.
const compact_file_approval_chrome_rows = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .question },
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .{ .row = .divider },
    .{ .row = .hint },
};

const spaced_file_approval_chrome_rows = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .question },
    .spacer,
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .spacer,
    .{ .row = .divider },
    .{ .row = .hint },
};

/// Rows painted above the diff: title, file path, blank.
const review_heading_rows = [_]FileApprovalChromeRow{ .{ .row = .header }, .{ .row = .path }, .spacer };

/// File approvals always review on the alternate screen; every other approval
/// moves there when its inline panel cannot fit, so the choices never leave
/// the terminal.
pub fn needsScreen(
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    layout: Layout,
    queued_rows: usize,
) !bool {
    if (request.file != null) return true;
    return !(try surface_frame.approvalFitsInline(alloc, request, layout, queued_rows));
}

pub fn transcriptDocumentPlan(
    approval: approval_prompt.Projection,
    screen_state: *const interaction_state.ApprovalScreenState,
    entries: []const transcript_blocks.TranscriptEntry,
    layout: Layout,
) !TranscriptDocumentPlan {
    if (approval.request.file == null or layout.rows < file_screen_min_rows) return .none;
    const review = try fileReviewSource(approval);
    if (!screen_state.file_document_hydrated and
        screen_state.document_scroll_rows == 0 and
        fileDocumentNeedsProgressiveFirstFrame(entries, review))
    {
        return .{ .progressive = entries.len > 0 };
    }
    return .projected;
}

pub fn paint(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    transcript_document: TranscriptDocument,
    layout: Layout,
    clear_display: bool,
    tint: selection_motion.Tint,
) !Paint {
    const request = approval.request;
    if (request.file == null) {
        return paintDecisionReview(alloc, approval, screen_state, layout, clear_display, tint);
    }
    return paintFileApproval(alloc, approval, screen_state, transcript_document, layout, clear_display, tint);
}

fn paintFileApproval(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    transcript_document: TranscriptDocument,
    layout: Layout,
    clear_display: bool,
    tint: selection_motion.Tint,
) !Paint {
    const locale = screen_state.locale;
    const request = approval.request;
    const file_request = request.file.?;
    if (layout.rows == 0 or layout.cols == 0) return error.InvalidApprovalScreenLayout;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("\x1b[?25l\x1b[H");
    // A normal file review rewrites every visible row. Avoid clearing the
    // alternate buffer on wheel and arrow redraws so unchanged chrome does
    // not flash before the review is repainted.
    if (clear_display or layout.rows < file_screen_min_rows) {
        try out.writer.writeAll("\x1b[2J");
    }

    var file_identity_visible = false;
    var changed_or_notice_visible = false;
    var all_decision_controls_visible = false;
    var document_scrollable = false;
    var needs_full_file_projection = false;
    if (layout.rows < file_screen_min_rows) {
        try paintCompactFileApproval(
            &out.writer,
            alloc,
            approval,
            file_request,
            layout.rows,
            layout.cols,
            locale,
            tint,
        );
    } else {
        const screen_layout = fileScreenLayout(layout.rows);
        const review = try fileReviewSource(approval);
        const progressive = transcript_document == .progressive;
        const document_result = if (progressive) blk: {
            needs_full_file_projection = true;
            break :blk try writeProgressiveFileDocumentRows(
                &out.writer,
                alloc,
                transcript_document.progressive,
                review,
                file_request,
                approval.choice_index,
                approval,
                screen_state.changed_or_notice_observed,
                screen_layout,
                layout.cols,
                locale,
                tint,
            );
        } else blk: {
            const transcript = switch (transcript_document) {
                .projected => |bytes| bytes,
                .none, .progressive => return error.MissingTranscriptProjection,
            };
            const transcript_layout = try TranscriptDocumentLayout.init(
                alloc,
                transcript,
                layout.cols,
            );
            defer transcript_layout.deinit(alloc);

            const document_layout = try fileDocumentLayout(
                alloc,
                transcript_layout.total_rows,
                review,
                screen_layout.chrome_rows.len,
                screen_layout.document_start_row,
                screen_layout.document_rows,
                layout.cols,
                locale,
            );
            screen_state.clampDocumentScroll(document_layout.maxScrollRows(), screen_layout.document_rows, .tail);

            break :blk try writeDocumentRows(
                &out.writer,
                alloc,
                transcript,
                transcript_layout,
                review,
                file_request,
                approval.choice_index,
                approval,
                screen_state.changed_or_notice_observed,
                screen_layout.chrome_rows,
                screen_state.document_scroll_rows,
                document_layout,
                locale,
                tint,
            );
        };
        if (progressive) {
            screen_state.markFileDocumentHydrated();
        } else {
            screen_state.clampDocumentScroll(document_result.max_scroll_rows, screen_layout.document_rows, .tail);
        }
        file_identity_visible = document_result.file_identity_visible;
        all_decision_controls_visible = document_result.all_decision_controls_visible;
        // The loading notice and bounded preview rows are partial evidence;
        // only the materialized full review may record an inspected change.
        changed_or_notice_visible = document_result.changed_or_notice_visible and
            !fileReviewLoading(approval);
        document_scrollable = document_result.max_scroll_rows > 0;
    }

    return .{
        .bytes = try out.toOwnedSlice(),
        .file_identity_visible = file_identity_visible,
        .all_decision_controls_visible = all_decision_controls_visible,
        .changed_or_notice_visible = changed_or_notice_visible,
        .document_scrollable = document_scrollable,
        .needs_full_file_projection = needs_full_file_projection,
    };
}

/// The alternate-screen review of an approval that is too tall to decide
/// inline: its exact action (the command, or the action and arguments)
/// becomes a scrolling document between the attribution and the choices.
fn paintDecisionReview(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    layout: Layout,
    clear_display: bool,
    tint: selection_motion.Tint,
) !Paint {
    const locale = screen_state.locale;
    const request = approval.request;
    if (layout.rows == 0 or layout.cols == 0) return error.InvalidApprovalScreenLayout;

    var encoded: ?approval_ui.ProjectedCommandText = if (approvalCommand(request)) |command|
        try approval_ui.projectCommandText(alloc, command)
    else
        null;
    defer if (encoded) |*value| value.deinit(alloc);
    // The panel supplies the wrapped attribution, question, reason and
    // choices; a command is scrolled from its own encoding instead.
    var panel = try approval_ui.ApprovalPanel.build(alloc, request, layout.cols, locale, false);
    defer panel.deinit(alloc);
    const document_rows = if (encoded) |value|
        try approval_ui.commandRowCount(value.bytes, commandReviewContentWidth(layout.cols))
    else
        panel.actionRows().count;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("\x1b[?25l\x1b[H");
    if (clear_display) try out.writer.writeAll("\x1b[2J");

    const header_rows = panel.headerRowCount();
    const review = reviewLayout(layout.rows, header_rows, panel.leadRowCount() - header_rows, document_rows, panel.choiceRowCount());
    var row: u16 = 1;
    if (review.top_rule) {
        try writeDocumentDividerRow(&out.writer, row, layout.cols, .solid);
        row += 1;
    }
    const lead_start: u16 = if (review.header_rows > 0) 0 else header_rows;
    const lead_rows = review.header_rows + review.detail_rows;
    for (0..lead_rows) |offset| {
        try writePanelScreenRow(&out.writer, alloc, &panel, approval, row, lead_start + @as(u16, @intCast(offset)), tint);
        row += 1;
    }

    const max_scroll_rows = if (encoded) |value|
        try writeCommandRows(&out.writer, value.bytes, screen_state.document_scroll_rows, row, review.document_rows, layout.cols)
    else
        try writeActionRows(&out.writer, alloc, &panel, approval, screen_state.document_scroll_rows, row, review.document_rows, tint);
    screen_state.clampDocumentScroll(max_scroll_rows, review.document_rows, .head);
    row += review.document_rows;
    if (review.gap) {
        try writeComposedRow(&out.writer, row, "");
        row += 1;
    }

    const first_choice_row = panel.choiceRowStart();
    for (0..review.choice_rows) |offset| {
        try writePanelScreenRow(&out.writer, alloc, &panel, approval, row, first_choice_row + @as(u16, @intCast(offset)), tint);
        row += 1;
    }
    // With no row left for the action at all, the first row's blank gutter
    // says the action is out of view.
    if (review.document_rows == 0 and document_rows > 0) try writeCutMark(&out.writer, 1, cut_above_glyph);
    if (review.bottom_rule) {
        try writeDocumentDividerRow(&out.writer, row, layout.cols, .solid);
        row += 1;
    }
    if (review.hint) {
        try writeCommandReviewHint(&out.writer, row, layout.cols, approval.can_amend_selected_choice(), max_scroll_rows > 0, locale);
    }

    return .{
        .bytes = try out.toOwnedSlice(),
        .file_identity_visible = false,
        .all_decision_controls_visible = review.choice_rows == panel.choiceRowCount(),
        .changed_or_notice_visible = false,
        .document_scrollable = max_scroll_rows > 0,
        .needs_full_file_projection = false,
    };
}

fn approvalCommand(request: anytype) ?[]const u8 {
    return approval_ui.commandTargetForApproval(request.label, request.command);
}

/// Hands out the review's rows by priority. Choices come first, then the
/// first row of the exact action, the attribution, and the hint row (Enter
/// confirms, Esc cancels). Then come the question and reason, up to three
/// document rows, the gap before the choices, the rule above the hint, and
/// the top rule. Rows left over go to the document. Attribution, question and
/// reason appear whole or not at all. Top to bottom: rule, attribution,
/// question and reason, document, gap, choices, rule, hint.
fn reviewLayout(rows: u16, header: u16, detail: u16, document: u16, choices: u16) ReviewLayout {
    var left = rows;
    var review: ReviewLayout = .{};
    review.choice_rows = takeRows(&left, choices);
    var document_rows = takeRows(&left, @min(document, 1));
    if (left >= header) review.header_rows = takeRows(&left, header);
    review.hint = takeRows(&left, 1) == 1;
    if (review.header_rows > 0 and left >= detail) review.detail_rows = takeRows(&left, detail);
    document_rows += takeRows(&left, @min(document, min_review_document_rows) -| document_rows);
    review.gap = takeRows(&left, 1) == 1;
    review.bottom_rule = takeRows(&left, 1) == 1;
    review.top_rule = takeRows(&left, 1) == 1;
    // Rows the document does not need stay blank between it and the choices.
    review.document_rows = document_rows + left;
    return review;
}

fn takeRows(left: *u16, wanted: u16) u16 {
    const taken = @min(left.*, wanted);
    left.* -= taken;
    return taken;
}

fn commandReviewContentWidth(width: u16) usize {
    return @as(usize, width) -| (display_width.visibleWidth("  $ ") + 1);
}

fn writeActionRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    panel: *const approval_ui.ApprovalPanel,
    approval: approval_prompt.Projection,
    scroll_rows: usize,
    start_row: u16,
    row_count: u16,
    tint: selection_motion.Tint,
) !usize {
    const action = panel.actionRows();
    const max_scroll_rows = @as(usize, action.count) -| row_count;
    const first: u16 = @intCast(@min(scroll_rows, max_scroll_rows));
    var painted: u16 = 0;
    while (painted < row_count and first + painted < action.count) : (painted += 1) {
        try writePanelScreenRow(writer, alloc, panel, approval, start_row + painted, action.start + first + painted, tint);
    }
    try writeCutMarks(writer, start_row, painted, first > 0, first + painted < action.count);
    try clearRows(writer, start_row + painted, row_count - painted);
    return max_scroll_rows;
}

const cut_above_glyph = "↑";
const cut_below_glyph = "↓";
const cut_both_glyph = "↕";

/// Marks a scrolled action whose rows continue off screen: the first cell of
/// the first visible row says rows are hidden above, the first cell of the
/// last visible row says rows are hidden below. Every action row leaves that
/// cell blank, so the mark costs no row and never covers the action's text.
fn writeCutMarks(writer: *std.Io.Writer, start_row: u16, painted: u16, hidden_above: bool, hidden_below: bool) !void {
    if (painted == 0) return;
    const last_row = start_row + painted - 1;
    if (hidden_above) try writeCutMark(writer, start_row, if (hidden_below and painted == 1) cut_both_glyph else cut_above_glyph);
    if (hidden_below and !(hidden_above and painted == 1)) try writeCutMark(writer, last_row, cut_below_glyph);
}

fn writeCutMark(writer: *std.Io.Writer, row: u16, glyph: []const u8) !void {
    try writer.print("\x1b[{d};1H", .{row});
    var builder: paper.RowBuilder = .init(writer, 1);
    try builder.appendRole(.muted, glyph);
}

fn writePanelScreenRow(
    writer: *std.Io.Writer,
    alloc: Allocator,
    panel: *const approval_ui.ApprovalPanel,
    approval: approval_prompt.Projection,
    row: u16,
    panel_row: u16,
    tint: selection_motion.Tint,
) !void {
    var composed = try panel.compose(alloc, approval, panel_row, tint);
    defer composed.deinit(alloc);
    try writeComposedRow(writer, row, composed.items);
}

fn writeCommandRows(
    writer: *std.Io.Writer,
    command: []const u8,
    scroll_rows: usize,
    start_row: u16,
    row_count: u16,
    width: u16,
) !usize {
    const content_width = commandReviewContentWidth(width);
    if (row_count == 0 or content_width == 0) return 0;

    const max_scroll_rows = try commandMaxScrollRows(command, content_width, row_count);
    const clamped_scroll_rows = @min(scroll_rows, max_scroll_rows);
    var rows = approval_ui.CommandRowIterator.init(command, content_width);
    var visual_row: usize = 0;
    var painted_rows: u16 = 0;
    while (try rows.next()) |command_row| {
        if (visual_row >= clamped_scroll_rows and painted_rows < row_count) {
            try writer.print("\x1b[{d};1H", .{start_row + painted_rows});
            try approval_ui.writeCommandRow(writer, command_row);
            try writer.writeAll("\x1b[K");
            painted_rows += 1;
        }
        visual_row += 1;
    }
    try writeCutMarks(writer, start_row, painted_rows, clamped_scroll_rows > 0, clamped_scroll_rows + painted_rows < visual_row);
    try clearRows(writer, start_row + painted_rows, row_count - painted_rows);
    return max_scroll_rows;
}

fn commandMaxScrollRows(command: []const u8, content_width: usize, row_count: u16) !usize {
    return @as(usize, try approval_ui.commandRowCount(command, content_width)) -| @as(usize, row_count);
}

fn writeCommandReviewHint(
    writer: *std.Io.Writer,
    row: u16,
    width: u16,
    can_amend_selected_choice: bool,
    scrollable: bool,
    locale: i18n.Locale,
) !void {
    try writer.print("\x1b[{d};1H" ++ paper.reset_style ++ "\x1b[K", .{row});
    var builder: paper.RowBuilder = .init(writer, width);
    try builder.inset(paper.sheet_inset);
    try paper.KeyHintRail.writeVariants(&builder, interaction_state.approvalHintVariants(can_amend_selected_choice, scrollable, locale));
}

pub fn fileApprovalAffirmativeReady(
    shell: anytype,
    approval: approval_prompt.Projection,
    screen_state: *const interaction_state.ApprovalScreenState,
) bool {
    if (fileReviewLoading(approval)) return false;
    const settled = approval_readiness.settledFileApproval(shell, approval) orelse return false;
    return approval_readiness.screenCommitSupportsAffirmative(settled, screen_state);
}

pub fn documentWheelDelta(direction: input_action.MouseWheel) i32 {
    return switch (direction) {
        .up => document_scroll_wheel_rows,
        .down => -document_scroll_wheel_rows,
    };
}

fn fileScreenLayout(rows: u16) FileScreenLayout {
    std.debug.assert(rows >= file_screen_min_rows);

    return .{
        .document_start_row = 1,
        .document_rows = rows,
        .chrome_rows = if (rows >= file_screen_spaced_controls_min_rows)
            &spaced_file_approval_chrome_rows
        else
            &compact_file_approval_chrome_rows,
    };
}

fn fileDocumentLayout(
    alloc: Allocator,
    transcript_rows: usize,
    review: FileReviewSource,
    chrome_row_count: usize,
    start_row: u16,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
) !FileDocumentLayout {
    const review_rows = try reviewVisualRowCountRange(alloc, review, 0, review.rowCount(), width, locale);
    const heading_start = transcript_rows +
        transcriptReviewSeparatorRowCount(transcript_rows, review_rows);
    const review_start = heading_start + review_heading_rows.len;
    const chrome_start = review_start + review_rows;
    return .{
        .transcript_rows = transcript_rows,
        .heading_start = heading_start,
        .review_start = review_start,
        .chrome_start = chrome_start,
        .document_rows = chrome_start + chrome_row_count,
        .start_row = start_row,
        .visible_rows = visible_rows,
        .width = width,
    };
}

fn fileDocumentNeedsProgressiveFirstFrame(
    entries: []const transcript_blocks.TranscriptEntry,
    review: FileReviewSource,
) bool {
    if (entries.len > progressive_transcript_entry_threshold or
        review.rowCount() > progressive_review_row_threshold)
    {
        return true;
    }
    for (entries) |entry| switch (entry) {
        .raw_bytes => |value| {
            if (value.bytes.len > progressive_transcript_byte_threshold) return true;
        },
        .semantic_notice => |value| {
            if (value.topic.len +| transcript_blocks.noticeBodyRetainedBytes(value.body) > progressive_transcript_byte_threshold) {
                return true;
            }
        },
        .user_turn => |value| {
            if (value.turn.text.len > progressive_transcript_byte_threshold) return true;
        },
        .assistant_turn => |value| {
            if (value.segments.text.items.len > progressive_transcript_byte_threshold) return true;
        },
        else => {},
    };
    return false;
}

fn paintCompactFileApproval(
    writer: *std.Io.Writer,
    alloc: Allocator,
    approval: approval_prompt.Projection,
    request: permission_request.FileApprovalRequest,
    rows: u16,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !void {
    const choice_rows = @min(@as(u16, 3), rows);
    for (0..choice_rows) |index| {
        _ = try writeFileChromeRow(
            writer,
            alloc,
            request,
            approval.choice_index,
            width,
            @intCast(index + 1),
            .{ .choice = @intCast(index) },
            false,
            false,
            approval,
            locale,
            tint,
        );
    }
}

fn writeFileChromeRow(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    width: u16,
    row: u16,
    kind: approval_ui.FileApprovalScreenRowKind,
    affirmative_visible: bool,
    document_scrollable: bool,
    amendment: approval_prompt.Projection,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !bool {
    const loading = fileReviewLoading(amendment);
    var composed = try approval_ui.composeFileApprovalScreenRow(
        alloc,
        request,
        amendment.request.origin,
        selected_choice,
        width,
        kind,
        affirmative_visible and !loading,
        if (loading)
            i18n.ui_approval.text(locale, .file_review_loading_hint)
        else
            i18n.ui_approval.text(locale, .file_resize_to_review),
        document_scrollable,
        amendment,
        locale,
        tint,
    );
    defer composed.text.deinit(alloc);
    try writeComposedRow(writer, row, composed.text.items);
    return composed.complete;
}

/// Walks the review exactly as it is painted: chunked viewport reads,
/// terminal-safe encoding, prefix-aware wrapping. Measurement and painting
/// must share this walk so the document layout cannot drift from the painted
/// rows. Returns the total visual row count.
const FileReviewSource = union(enum) {
    full: *const diff_mod.FileReview,
    preview: diff_mod.FileChangePreview,
    /// A root request whose full review has not materialized yet: the bounded
    /// payload preview followed by one loading notice row. It never carries
    /// evidence that unlocks an affirmative choice.
    loading: diff_mod.FileChangePreview,

    fn rowCount(self: FileReviewSource) usize {
        return switch (self) {
            .full => |review| review.rowCount(),
            .preview => |value| previewRowCount(value),
            .loading => |value| previewRowCount(value) + 1,
        };
    }

    fn viewport(
        self: FileReviewSource,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!diff_mod.ReviewViewport {
        return switch (self) {
            .full => |review| review.viewport(alloc, start_row, max_rows),
            .preview, .loading => |value| blk: {
                const total_rows = self.rowCount();
                const start = @min(start_row, total_rows);
                const count = @min(max_rows, total_rows - start);
                const lines = try alloc.alloc(diff_mod.ReviewLine, count);
                for (lines, start..) |*line, index| {
                    line.* = if (index < previewRowCount(value))
                        previewReviewLine(value, index)
                    else
                        .{ .op = .notice, .text = "" };
                }
                break :blk .{ .lines = lines, .total_rows = total_rows };
            },
        };
    }

    fn rowText(
        self: FileReviewSource,
        buf: []u8,
        logical_row: usize,
        line: diff_mod.ReviewLine,
        locale: i18n.Locale,
    ) ![]const u8 {
        return switch (self) {
            .full => diff_mod.reviewLineText(buf, line, locale),
            .preview, .loading => |preview| if (logical_row >= previewRowCount(preview))
                i18n.ui_approval.text(locale, .file_review_loading)
            else if (preview.lines.len == 0)
                diff_mod.reviewLineText(buf, line, locale)
            else
                diff_mod.previewLineText(buf, preview, preview.lines[logical_row], locale),
        };
    }
};

fn previewRowCount(preview: diff_mod.FileChangePreview) usize {
    return @max(preview.lines.len, 1);
}

fn previewReviewLine(preview: diff_mod.FileChangePreview, index: usize) diff_mod.ReviewLine {
    if (preview.lines.len == 0) return .{ .op = .notice, .text = "No content changes" };
    const source = preview.lines[index];
    return .{
        .op = if (source.op == .elision) .notice else source.op,
        .old_line = source.old_line,
        .new_line = source.new_line,
        .text = source.text,
    };
}

fn fileReviewSource(approval: approval_prompt.Projection) !FileReviewSource {
    if (approval.currentReview()) |review| return .{ .full = review };
    const file_request = approval.request.file orelse return error.MissingFileApprovalRequest;
    return switch (approval.request.origin) {
        .active_session => .{ .loading = file_request.preview },
        .subagent => .{ .preview = file_request.preview },
    };
}

/// Root file approvals accept only against the full immutable review; until
/// the parent materializes it the screen shows a loading review.
fn fileReviewLoading(approval: approval_prompt.Projection) bool {
    return approval.request.file != null and
        approval.request.origin == .active_session and
        approval.currentReview() == null;
}

fn walkReviewRowsRange(
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    width: u16,
    visitor: anytype,
    locale: i18n.Locale,
) !usize {
    var logical_start = @min(first_logical_row, review.rowCount());
    var visual_row: usize = 0;
    const logical_end = @min(review.rowCount(), logical_start +| logical_row_count);
    while (logical_start < logical_end) {
        const logical_count = @min(@as(usize, 64), logical_end - logical_start);
        const viewport = try review.viewport(alloc, logical_start, logical_count);
        defer viewport.deinit(alloc);

        for (viewport.lines, 0..) |line, line_index| {
            var elision_text: [256]u8 = undefined;
            const text = try review.rowText(&elision_text, logical_start + line_index, line, locale);
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                text,
                std.math.maxInt(usize),
            );
            defer encoded.deinit(alloc);
            if (encoded.truncated) return error.TruncatedReviewLine;

            var encoded_offset: usize = 0;
            var first_segment = true;
            while (first_segment or encoded_offset < encoded.bytes.len) {
                const available_width: usize =
                    @as(usize, width) -| reviewPrefixWidth(line, first_segment);
                const segment = if (available_width > 0)
                    text_utils.prefixTerminalSafeByWidth(
                        encoded.bytes[encoded_offset..],
                        available_width,
                    )
                else
                    "";
                if (encoded_offset < encoded.bytes.len and segment.len == 0) {
                    return error.ReviewLineDoesNotFit;
                }
                try visitor.visitRow(line, segment, first_segment, visual_row);
                visual_row += 1;
                encoded_offset += segment.len;
                first_segment = false;
            }
        }
        logical_start += viewport.lines.len;
    }
    return visual_row;
}

fn reviewVisualRowCountRange(
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    width: u16,
    locale: i18n.Locale,
) !usize {
    const counter = struct {
        fn visitRow(_: @This(), _: diff_mod.ReviewLine, _: []const u8, _: bool, _: usize) !void {}
    }{};
    return walkReviewRowsRange(
        alloc,
        review,
        first_logical_row,
        logical_row_count,
        width,
        counter,
        locale,
    );
}

const DocumentPaintResult = struct {
    file_identity_visible: bool,
    all_decision_controls_visible: bool,
    changed_or_notice_visible: bool,
    max_scroll_rows: usize,
};

const ChromePaintResult = struct {
    file_identity_visible: bool = false,
    all_decision_controls_visible: bool = false,
    painted_rows: u16 = 0,
};

fn writeProgressiveFileDocumentRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    transcript_present: bool,
    review: FileReviewSource,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    screen_layout: FileScreenLayout,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !DocumentPaintResult {
    const visible_rows: usize = screen_layout.document_rows;
    const chrome_visible_rows = @min(screen_layout.chrome_rows.len, visible_rows);
    const available_review_rows = visible_rows - chrome_visible_rows;
    const review_logical_rows = @min(review.rowCount(), available_review_rows);
    const review_logical_start = review.rowCount() - review_logical_rows;
    const review_visual_rows = try reviewVisualRowCountRange(
        alloc,
        review,
        review_logical_start,
        review_logical_rows,
        width,
        locale,
    );
    const review_visible_rows = @min(review_visual_rows, available_review_rows);
    const leading_blank_rows = available_review_rows - review_visible_rows;
    const document_scrollable = transcript_present or
        review_logical_start > 0 or
        review_visual_rows > review_visible_rows;

    try clearRows(
        writer,
        screen_layout.document_start_row,
        @intCast(leading_blank_rows),
    );
    const review_result = try writeReviewRowsRange(
        writer,
        alloc,
        review,
        review_logical_start,
        review_logical_rows,
        review_visual_rows - review_visible_rows,
        screen_layout.document_start_row + @as(u16, @intCast(leading_blank_rows)),
        review_visible_rows,
        width,
        locale,
    );
    const chrome_start_offset = screen_layout.chrome_rows.len - chrome_visible_rows;
    const chrome_result = try writeFileChromeRows(
        writer,
        alloc,
        request,
        selected_choice,
        amendment,
        changed_or_notice_observed,
        screen_layout.chrome_rows,
        chrome_start_offset,
        screen_layout.chrome_rows.len,
        screen_layout.document_start_row +
            @as(u16, @intCast(leading_blank_rows)) +
            review_result.painted_rows,
        width,
        review_result.changed_or_notice_visible,
        document_scrollable,
        locale,
        tint,
    );
    return .{
        .file_identity_visible = chrome_result.file_identity_visible,
        .all_decision_controls_visible = chrome_result.all_decision_controls_visible,
        .changed_or_notice_visible = review_result.changed_or_notice_visible,
        .max_scroll_rows = @intFromBool(document_scrollable),
    };
}

fn writeDocumentRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    transcript: []const u8,
    transcript_layout: TranscriptDocumentLayout,
    review: FileReviewSource,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    chrome_rows: []const FileApprovalChromeRow,
    scroll_rows: usize,
    document_layout: FileDocumentLayout,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !DocumentPaintResult {
    if (document_layout.visible_rows == 0) {
        return .{
            .file_identity_visible = false,
            .all_decision_controls_visible = false,
            .changed_or_notice_visible = false,
            .max_scroll_rows = 0,
        };
    }

    const window = document_layout.visibleWindow(scroll_rows);
    const max_scroll_rows = document_layout.maxScrollRows();

    var painted_rows: u16 = 0;
    if (window.start < document_layout.transcript_rows) {
        const transcript_end = @min(window.end, document_layout.transcript_rows);
        painted_rows = try writeTranscriptRows(
            writer,
            alloc,
            transcript,
            transcript_layout,
            window.start,
            transcript_end,
            document_layout.start_row,
            document_layout.width,
        );
    }

    var changed_or_notice_visible = false;
    if (window.end > document_layout.transcript_rows and
        window.start < document_layout.heading_start)
    {
        const separator_start = window.start -| document_layout.transcript_rows;
        const separator_end = @min(window.end, document_layout.heading_start) -
            document_layout.transcript_rows;
        painted_rows += try writeTranscriptReviewSeparatorRows(
            writer,
            separator_start,
            separator_end,
            document_layout.start_row + painted_rows,
            document_layout.width,
        );
    }

    if (window.end > document_layout.heading_start and
        window.start < document_layout.review_start)
    {
        const heading = try writeFileChromeRows(
            writer,
            alloc,
            request,
            selected_choice,
            amendment,
            changed_or_notice_observed,
            &review_heading_rows,
            window.start -| document_layout.heading_start,
            @min(window.end, document_layout.review_start) - document_layout.heading_start,
            document_layout.start_row + painted_rows,
            document_layout.width,
            false,
            max_scroll_rows > 0,
            locale,
            tint,
        );
        painted_rows += heading.painted_rows;
    }

    if (window.end > document_layout.review_start and
        window.start < document_layout.chrome_start)
    {
        const review_start = window.start -| document_layout.review_start;
        const review_end = @min(window.end, document_layout.chrome_start) -
            document_layout.review_start;
        const review_result = try writeReviewRowsRange(
            writer,
            alloc,
            review,
            0,
            review.rowCount(),
            review_start,
            document_layout.start_row + painted_rows,
            review_end - review_start,
            document_layout.width,
            locale,
        );
        painted_rows += review_result.painted_rows;
        changed_or_notice_visible = review_result.changed_or_notice_visible;
    }

    var chrome_result = ChromePaintResult{};
    if (window.end > document_layout.chrome_start) {
        const chrome_start_offset = window.start -| document_layout.chrome_start;
        const chrome_end_offset = window.end - document_layout.chrome_start;
        chrome_result = try writeFileChromeRows(
            writer,
            alloc,
            request,
            selected_choice,
            amendment,
            changed_or_notice_observed,
            chrome_rows,
            chrome_start_offset,
            chrome_end_offset,
            document_layout.start_row + painted_rows,
            document_layout.width,
            changed_or_notice_visible,
            max_scroll_rows > 0,
            locale,
            tint,
        );
        painted_rows += chrome_result.painted_rows;
    }

    try clearRows(
        writer,
        document_layout.start_row + painted_rows,
        document_layout.visible_rows - painted_rows,
    );
    return .{
        .file_identity_visible = chrome_result.file_identity_visible,
        .all_decision_controls_visible = chrome_result.all_decision_controls_visible,
        .changed_or_notice_visible = changed_or_notice_visible,
        .max_scroll_rows = max_scroll_rows,
    };
}

fn transcriptReviewSeparatorRowCount(transcript_rows: usize, review_rows: usize) usize {
    return if (transcript_rows > 0 and review_rows > 0)
        transcript_review_separator_rows
    else
        0;
}

fn writeTranscriptReviewSeparatorRows(
    writer: *std.Io.Writer,
    start_offset: usize,
    end_offset: usize,
    start_row: u16,
    width: u16,
) !u16 {
    var painted_rows: u16 = 0;
    for (start_offset..end_offset) |offset| {
        const row = start_row + painted_rows;
        if (offset == 0)
            try writeComposedRow(writer, row, "")
        else
            try writeDocumentDividerRow(writer, row, width, .solid);
        painted_rows += 1;
    }
    return painted_rows;
}

fn writeFileChromeRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    chrome_rows: []const FileApprovalChromeRow,
    start_offset: usize,
    end_offset: usize,
    start_row: u16,
    width: u16,
    changed_or_notice_visible: bool,
    document_scrollable: bool,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !ChromePaintResult {
    var result = ChromePaintResult{};
    var choices_visible: u8 = 0;
    var choices_complete = true;
    var affirmative_visible = false;

    for (chrome_rows[start_offset..end_offset]) |chrome_row| {
        const row = start_row + result.painted_rows;
        switch (chrome_row) {
            .spacer => try writeComposedRow(writer, row, ""),
            .dotted_divider => try writeDocumentDividerRow(writer, row, width, .dotted),
            .row => |kind| {
                const complete = try writeFileChromeRow(
                    writer,
                    alloc,
                    request,
                    selected_choice,
                    width,
                    row,
                    kind,
                    affirmative_visible,
                    document_scrollable,
                    amendment,
                    locale,
                    tint,
                );
                switch (kind) {
                    .question => {
                        result.file_identity_visible = complete;
                        affirmative_visible = complete and
                            (changed_or_notice_visible or changed_or_notice_observed);
                    },
                    .choice => {
                        choices_visible += 1;
                        choices_complete = choices_complete and complete;
                    },
                    else => {},
                }
            },
        }
        result.painted_rows += 1;
    }
    result.all_decision_controls_visible = choices_visible == 3 and choices_complete;
    return result;
}

fn writeTranscriptRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    bytes: []const u8,
    transcript_layout: TranscriptDocumentLayout,
    document_start: usize,
    document_end: usize,
    start_row: u16,
    width: u16,
) !u16 {
    if (transcript_layout.checkpoints.len == 0) return 0;
    var painted_rows: u16 = 0;
    var control_cursor = try transcript_painter.TranscriptDocumentControlCursor.init(
        alloc,
        bytes,
        width,
    );
    defer control_cursor.deinit();
    const checkpoint = transcript_layout.checkpoints[
        transcript_layout.checkpointForVisualRow(document_start)
    ];
    var line_start = checkpoint.byte_start;
    var line_visual_start = checkpoint.visual_start;
    while (line_start < bytes.len and line_visual_start < document_end) {
        const relative_newline = std.mem.findScalar(u8, bytes[line_start..], '\n');
        const line_end = if (relative_newline) |offset| line_start + offset else bytes.len;
        const line = bytes[line_start..line_end];
        const line_visual_rows = visualRowsForLine(line, width);
        const line_visual_end = line_visual_start + line_visual_rows;
        const local_start: u16 = @intCast(document_start -| line_visual_start);
        const local_end: u16 = @intCast(
            @min(document_end, line_visual_end) - line_visual_start,
        );
        var local_row = local_start;
        while (local_row < local_end) : (local_row += 1) {
            const raw_start = line_start + skipVisualRowsInLine(line, width, local_row);
            const raw_end = line_start + skipVisualRowsInLine(line, width, local_row + 1);
            const prepared = try control_cursor.prepareAppendBytes(
                alloc,
                raw_start,
                raw_end,
                true,
            );
            defer if (prepared.len > 0) mem_utils.free(alloc, prepared);
            const row_bytes = if (prepared.len > 0) prepared else bytes[raw_start..raw_end];
            try writeComposedRow(writer, start_row + painted_rows, row_bytes);
            painted_rows += 1;
        }
        line_visual_start = line_visual_end;
        if (relative_newline == null) break;
        line_start = line_end + 1;
    }
    return painted_rows;
}

const ReviewRowPainter = struct {
    writer: *std.Io.Writer,
    alloc: Allocator,
    scroll_rows: usize,
    start_row: u16,
    max_rows: usize,
    painted_rows: u16 = 0,
    changed_or_notice_visible: bool = false,

    fn visitRow(
        self: *ReviewRowPainter,
        line: diff_mod.ReviewLine,
        segment: []const u8,
        first_segment: bool,
        visual_row: usize,
    ) !void {
        if (visual_row < self.scroll_rows) return;
        if (@as(usize, self.painted_rows) >= self.max_rows) return;

        var line_out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&line_out);
        try appendReviewPrefix(&line_out.writer, line, first_segment);
        try line_out.writer.writeAll(reviewStyle(line.op));
        try line_out.writer.writeAll(segment);
        try writeComposedRow(
            self.writer,
            self.start_row + self.painted_rows,
            line_out.written(),
        );
        if (reviewLineQualifies(line.op)) {
            self.changed_or_notice_visible = true;
        }
        self.painted_rows += 1;
    }
};

fn writeReviewRowsRange(
    writer: *std.Io.Writer,
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    scroll_rows: usize,
    start_row: u16,
    max_rows: usize,
    width: u16,
    locale: i18n.Locale,
) !ReviewPaintResult {
    if (max_rows == 0) {
        return .{
            .changed_or_notice_visible = false,
            .painted_rows = 0,
        };
    }

    var painter = ReviewRowPainter{
        .writer = writer,
        .alloc = alloc,
        .scroll_rows = scroll_rows,
        .start_row = start_row,
        .max_rows = max_rows,
    };
    _ = try walkReviewRowsRange(
        alloc,
        review,
        first_logical_row,
        logical_row_count,
        width,
        &painter,
        locale,
    );
    return .{
        .changed_or_notice_visible = painter.changed_or_notice_visible,
        .painted_rows = painter.painted_rows,
    };
}

fn writeComposedRow(
    writer: *std.Io.Writer,
    row: u16,
    text: []const u8,
) !void {
    try writer.print("\x1b[{d};1H", .{row});
    // Clear before writing so a full-width transcript row cannot erase itself after a wrap reset.
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
    try writer.writeAll(text);
    try writer.writeAll(ui_render.reset_style);
}

fn writeDocumentDividerRow(
    writer: *std.Io.Writer,
    row: u16,
    width: u16,
    kind: paper.QuietRule.Kind,
) !void {
    try writer.print("\x1b[{d};1H", .{row});
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
    try (paper.QuietRule{ .width = width, .kind = kind }).write(writer);
}

fn clearRows(writer: *std.Io.Writer, start_row: u16, count: u16) !void {
    var offset: u16 = 0;
    while (offset < count) : (offset += 1) {
        try writeComposedRow(writer, start_row + offset, "");
    }
}

fn reviewPrefixWidth(line: diff_mod.ReviewLine, first_segment: bool) usize {
    if (!first_segment) return review_line_number_min_width + 5;
    if (line.op == .notice) return review_line_number_min_width + 4;
    return reviewNumberWidth(line) + 5;
}

fn reviewNumberWidth(line: diff_mod.ReviewLine) usize {
    const number = line.new_line orelse line.old_line orelse return review_line_number_min_width;
    return @max(review_line_number_min_width, decimalDigits(number));
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) {
        remaining /= 10;
    }
    return digits;
}

fn appendReviewPrefix(
    writer: *std.Io.Writer,
    line: diff_mod.ReviewLine,
    first_segment: bool,
) !void {
    if (!first_segment) {
        try writeSpaces(writer, review_line_number_min_width + 5);
        return;
    }

    try writeSpaces(writer, 2);
    if (line.op == .notice) {
        try writeSpaces(writer, review_line_number_min_width + 2);
        return;
    }

    var number_buf: [16]u8 = undefined;
    const number_text = if (line.new_line orelse line.old_line) |number|
        try std.fmt.bufPrint(&number_buf, "{d}", .{number})
    else
        "";
    try writeSpaces(
        writer,
        reviewNumberWidth(line) -| display_width.visibleWidth(number_text),
    );
    // The number and +/- sign carry the marker accent (green/red); the line
    // text stays neutral. Uncolored markers use the muted text role.
    const marker_style = reviewMarkerStyle(line.op);
    try writer.writeAll(if (marker_style.len != 0) marker_style else shared_theme.roleStyle(.muted));
    try writer.writeAll(number_text);
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll(" ");

    const op = switch (line.op) {
        .addition => "+",
        .deletion => "-",
        .context => " ",
        .elision => "⋯",
        .notice => unreachable,
    };
    try writer.writeAll(if (marker_style.len != 0) marker_style else reviewStyle(line.op));
    try writer.writeAll(op);
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll(" ");
}

fn writeSpaces(writer: *std.Io.Writer, count: usize) !void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        try writer.writeAll(" ");
    }
}

fn reviewStyle(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => shared_theme.current().diff_added_style,
        .deletion => shared_theme.current().diff_removed_style,
        .notice, .context, .elision => shared_theme.roleStyle(.muted),
    };
}

fn reviewMarkerStyle(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => ui_render.diff_added_marker_style,
        .deletion => ui_render.diff_removed_marker_style,
        .notice, .context, .elision => "",
    };
}

fn reviewLineQualifies(op: diff_mod.PreviewOp) bool {
    return switch (op) {
        .addition, .deletion, .notice => true,
        .context, .elision => false,
    };
}

fn testLayout(rows: u16, cols: u16) Layout {
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = 1,
        .divider_top_row = 1,
        .input_row = 1,
        .divider_bottom_row = 1,
        .hint_row = 1,
    };
}

fn paintTest(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    entries: []const transcript_blocks.TranscriptEntry,
    styles: transcript_blocks.Styles,
    layout: Layout,
    clear_display: bool,
    tint: selection_motion.Tint,
) !Paint {
    return switch (try transcriptDocumentPlan(approval, screen_state, entries, layout)) {
        .none => paint(alloc, approval, screen_state, .none, layout, clear_display, tint),
        .progressive => |present| paint(
            alloc,
            approval,
            screen_state,
            .{ .progressive = present },
            layout,
            clear_display,
            tint,
        ),
        .projected => {
            const transcript = try transcript_blocks.renderEntriesToBytes(
                alloc,
                entries,
                layout.cols,
                styles,
            );
            defer mem_utils.free(alloc, transcript);
            return paint(
                alloc,
                approval,
                screen_state,
                .{ .projected = transcript },
                layout,
                clear_display,
                tint,
            );
        },
    };
}

const test_preview_lines = [_]diff_mod.PreviewLine{
    .{
        .op = .addition,
        .new_line = 1,
        .text = "changed",
    },
};

fn testFileRequest() permission_request.PermissionRequest {
    return .{
        .id = 44,
        .label = "edit_file note.txt",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = "note.txt",
                .lines = &test_preview_lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
}

const TestShell = struct {
    render_requests: render_request.RenderRequestState = .{},
    layout: Layout = testLayout(24, 80),
    terminal_dimensions_invalid: bool = false,
    pending_resize_observation: ?u8 = null,
};

fn recordPaintCommit(
    screen_state: *interaction_state.ApprovalScreenState,
    approval: *const approval_prompt.ApprovalPrompt,
    layout: Layout,
    painted: anytype,
) void {
    screen_state.recordScreenCommit(approval.request.?.id, .{
        .request_id = approval.request.?.id,
        .request_generation = approval.request_generation,
        .rows = layout.rows,
        .cols = layout.cols,
        .file_identity_visible = painted.file_identity_visible,
        .all_decision_controls_visible = painted.all_decision_controls_visible,
        .changed_or_notice_visible = painted.changed_or_notice_visible,
        .document_scrollable = painted.document_scrollable,
    });
}

test "command approval screen wraps and scrolls a complete command review" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(alloc);
    try label.appendSlice(alloc, "shell.run printf '%s' 'LONG_COMMAND_APPROVAL_START");
    try label.appendNTimes(alloc, 'x', 2048);
    try label.appendSlice(alloc, "LONG_COMMAND_APPROVAL_END'");

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = label.items }));
    try std.testing.expect(try needsScreen(
        alloc,
        approval.request.?.view(),
        testLayout(12, 32),
        0,
    ));

    var first = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(12, 32), true, .{});
    defer first.deinit(alloc);
    try std.testing.expect(first.document_scrollable);
    try std.testing.expectEqual(@as(usize, 0), screen_state.document_scroll_rows);

    screen_state.scrollDocument(-100_000);
    var last = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(12, 32), false, .{});
    defer last.deinit(alloc);
    try std.testing.expect(last.document_scrollable);
    try std.testing.expect(screen_state.document_scroll_rows > 0);

    const rows = try testScreenRows(alloc, last.bytes, 12, 32);
    defer freeTestScreenRows(alloc, rows);
    // Wrapped rows joined without their indents read as the command again.
    var visible: std.ArrayList(u8) = .empty;
    defer visible.deinit(alloc);
    for (rows) |row| try visible.appendSlice(alloc, std.mem.trimStart(u8, row, " "));
    try std.testing.expect(std.mem.find(u8, visible.items, "LONG_COMMAND_APPROVAL_END") != null);
    // The scrolled review keeps every choice and its hint row.
    try std.testing.expect(last.all_decision_controls_visible);
    try std.testing.expect(std.mem.find(u8, rows[rows.len - 1], "esc") != null);
}

test "command approval screen paints wrapped rows at word boundaries and keeps raw newlines" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { label: []const u8, command: ?[]const u8 = null, rows: u16, cols: u16, expected: []const []const u8 }{
        .{ .label = "shell.run cat <<'EOF'...", .command = "cat <<'EOF'\nline one\nEOF", .rows = 16, .cols = 80, .expected = &.{ "  $ cat <<'EOF'", "    line one", "    EOF" } },
        .{ .label = "shell.run curl --header alpha --header bravo", .rows = 13, .cols = 32, .expected = &.{ "  $ curl --header alpha", "    --header bravo" } },
    };
    for (cases) |case| {
        var screen_state = interaction_state.ApprovalScreenState{};
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try std.testing.expect(try approval.syncRequest(alloc, .{ .label = case.label, .command = case.command }));

        var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(case.rows, case.cols), true, .{});
        defer rendered.deinit(alloc);
        const rows = try testScreenRows(alloc, rendered.bytes, case.rows, case.cols);
        defer freeTestScreenRows(alloc, rows);
        const start = for (rows, 0..) |row, index| {
            if (std.mem.startsWith(u8, row, "  $ ")) break index;
        } else return error.TestExpectedEqual;
        for (case.expected, start..) |expected, index| {
            try std.testing.expectEqualStrings(expected, rows[index]);
        }
        if (case.cols == 80) {
            var actual = try vt_emulator.Grid.init(alloc, case.cols, case.rows);
            defer actual.deinit();
            try actual.feed(rendered.bytes);
            const cell = actual.cellAt(1, 1).?;
            try std.testing.expectEqual(@as(u21, '─'), cell.codepoint);
            var expected = try vt_emulator.Grid.init(alloc, 2, 1);
            defer expected.deinit();
            if (shared_theme.colorEnabled()) try expected.feed(shared_theme.roleStyle(.border));
            try expected.feed("─");
            try std.testing.expect(cell.style.fg.eql(expected.cellAt(1, 1).?.style.fg));
        }
    }
}

/// Trimmed text of every grid row after feeding `bytes`; caller frees.
fn testScreenRows(alloc: Allocator, bytes: []const u8, rows: u16, cols: u16) ![][]u8 {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    try grid.feed(bytes);
    const out = try alloc.alloc([]u8, rows);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| alloc.free(row);
        alloc.free(out);
    }
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    while (filled < rows) : (filled += 1) {
        row_text.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(filled + 1), &row_text);
        out[filled] = try alloc.dupe(u8, row_text.items);
    }
    return out;
}

fn freeTestScreenRows(alloc: Allocator, rows: [][]u8) void {
    for (rows) |row| alloc.free(row);
    alloc.free(rows);
}

fn findTestRow(rows: []const []u8, needle: []const u8) ?usize {
    for (rows, 0..) |row, index| {
        if (std.mem.find(u8, row, needle) != null) return index;
    }
    return null;
}

test "command review keeps every choice whole and attribution above the command at narrow widths" {
    const alloc = std.testing.allocator;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run rm -rf build (risk: command may remove files forcefully; safer: inspect targets first)",
        .command = "rm -rf build && zig build -Doptimize=ReleaseSafe && printf '%s\\n' one two three four five six",
    }));
    for ([_][2]u16{ .{ 12, 60 }, .{ 20, 40 }, .{ 8, 40 } }) |size| {
        var screen_state = interaction_state.ApprovalScreenState{};
        var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(size[0], size[1]), true, .{});
        defer rendered.deinit(alloc);
        const rows = try testScreenRows(alloc, rendered.bytes, size[0], size[1]);
        defer freeTestScreenRows(alloc, rows);
        const screen = try std.mem.join(alloc, "\n", rows);
        defer alloc.free(screen);
        try std.testing.expect(rendered.all_decision_controls_visible);
        for ([_][]const u8{ "Yes", "don't", "again", "exact", "command", "No" }) |word| {
            try std.testing.expect(std.mem.find(u8, screen, word) != null);
        }
        try std.testing.expect(std.mem.find(u8, screen, "…") == null);
        // Enter and Esc stay explained before any rule or gap is drawn.
        try std.testing.expect(std.mem.find(u8, screen, "esc") != null);
        if (size[0] >= 12) {
            // The reason wraps; its last words are never cut at the edge.
            try std.testing.expect(std.mem.find(u8, screen, "targets first") != null);
        }
    }
}

test "command review at 60x12 gives free rows to the hint before rules" {
    const alloc = std.testing.allocator;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = "shell.run rm -rf build (risk: command may remove files forcefully; safer: inspect targets first)",
        .command = "# shell.run profile=user shell=/usr/bin/zsh\nrm -rf build && zig build -Doptimize=ReleaseSafe && printf '%s\\n' one two three four five six",
    }));
    var screen_state = interaction_state.ApprovalScreenState{};
    var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(12, 60), true, .{});
    defer rendered.deinit(alloc);
    const rows = try testScreenRows(alloc, rendered.bytes, 12, 60);
    defer freeTestScreenRows(alloc, rows);

    // Twelve rows hold the hint, three choices, the gap, three command rows,
    // attribution, question and a two-row reason: no room is left for rules,
    // and none is left blank except the gap above the choices.
    try std.testing.expect(std.mem.find(u8, rows[11], "enter") != null);
    try std.testing.expect(std.mem.find(u8, rows[11], "esc") != null);
    try std.testing.expect(std.mem.find(u8, rows[8], "1. Yes") != null);
    try std.testing.expect(std.mem.find(u8, rows[10], "3. No") != null);
    try std.testing.expectEqual(@as(usize, 0), rows[7].len);
    try std.testing.expect(std.mem.find(u8, rows[0], "Permission needed") != null);
    const command = findTestRow(rows, "$ rm -rf build") orelse return error.TestExpectedEqual;
    for (rows[0..7]) |row| try std.testing.expect(row.len > 0);
    try std.testing.expect(command < 7);
    try std.testing.expect(findTestRow(rows, "─") == null);
    try std.testing.expect(rendered.all_decision_controls_visible);
}

fn countRowsStartingWith(rows: []const []u8, glyph: []const u8) usize {
    var count: usize = 0;
    for (rows) |row| count += @intFromBool(std.mem.startsWith(u8, row, glyph));
    return count;
}

test "approval review marks hidden action rows in each direction at every scroll position" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const long_command = "printf '%s\\n' alpha" ++ (" word" ** 36) ++ " END_OF_COMMAND";
    const cases = [_]struct { label: []const u8, command: []const u8 }{
        .{ .label = "shell.run rm -rf build (risk: command may remove files forcefully; safer: inspect targets first)", .command = "rm -rf build && zig build -Doptimize=ReleaseSafe && printf '%s\\n' one two three four five six" },
        .{ .label = "shell.run printf", .command = long_command },
    };
    for (cases) |case| {
        var approval = approval_prompt.ApprovalPrompt{};
        defer approval.deinit(alloc);
        try std.testing.expect(try approval.syncRequest(alloc, .{ .label = case.label, .command = case.command }));
        for ([_][2]u16{ .{ 8, 40 }, .{ 12, 60 } }) |size| {
            const layout = testLayout(size[0], size[1]);
            var screen_state = interaction_state.ApprovalScreenState{};
            var seen_end = false;
            var positions: usize = 0;
            while (true) : (positions += 1) {
                var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, layout, positions == 0, .{});
                defer rendered.deinit(alloc);
                const rows = try testScreenRows(alloc, rendered.bytes, size[0], size[1]);
                defer freeTestScreenRows(alloc, rows);

                const scroll = screen_state.document_scroll_rows;
                const max = if (rendered.document_scrollable) screen_state.document_max_scroll_rows else 0;
                try std.testing.expect(rendered.all_decision_controls_visible);
                for ([_][]const u8{ "1. Yes", "3. No" }) |choice| try std.testing.expect(findTestRow(rows, choice) != null);
                // A mark appears exactly when rows are hidden in its direction.
                try std.testing.expectEqual(@intFromBool(scroll > 0), countRowsStartingWith(rows, cut_above_glyph));
                try std.testing.expectEqual(@intFromBool(scroll < max), countRowsStartingWith(rows, cut_below_glyph));
                // The mark sits in the action's blank gutter, never over its text.
                for (rows) |row| {
                    if (std.mem.startsWith(u8, row, cut_above_glyph) or std.mem.startsWith(u8, row, cut_below_glyph)) {
                        try std.testing.expect(std.mem.startsWith(u8, row[cut_above_glyph.len..], "   ") or
                            std.mem.startsWith(u8, row[cut_above_glyph.len..], " $ "));
                    }
                }
                // The hint names the scroll keys whenever there is more to read.
                try std.testing.expectEqual(rendered.document_scrollable, std.mem.find(u8, rows[rows.len - 1], "pgup/pgdn") != null);
                seen_end = seen_end or findTestRow(rows, "END_OF_COMMAND") != null;

                screen_state.scrollDocument(screen_state.documentPageDelta(false));
                if (scroll == max) {
                    // Paging past the end stays at the end.
                    try std.testing.expectEqual(max, screen_state.document_scroll_rows);
                    break;
                }
                try std.testing.expect(screen_state.document_scroll_rows > scroll);
            }
            if (std.mem.endsWith(u8, case.command, "END_OF_COMMAND")) {
                try std.testing.expect(positions >= 1);
                try std.testing.expect(seen_end);
            }

            // Paging back stops at the start, then stays there.
            while (screen_state.document_scroll_rows > 0) screen_state.scrollDocument(screen_state.documentPageDelta(true));
            screen_state.scrollDocument(screen_state.documentPageDelta(true));
            try std.testing.expectEqual(@as(usize, 0), screen_state.document_scroll_rows);
        }
    }
}

test "approval fit measures escaped command bytes at the rows the panel and review paint" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    // Control bytes display as four-cell escapes (`\x01`), so a row measured
    // on the raw bytes would come out shorter than the row painted.
    const command = "printf 'a\x01b\x02c' && echo" ++ (" x\x1bq\x07y" ** 9) ++ " \x7fEND";
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run printf", .command = command }));
    const request = approval.request.?.view();
    var encoded = try approval_ui.projectCommandText(alloc, command);
    defer encoded.deinit(alloc);

    for ([_]u16{ 40, 60 }) |width| {
        // Inline: the fit decision counts the rows the widest locale's panel
        // paints, and those rows hold the whole escaped command; a row
        // measured on narrower text would be clipped at the edge.
        const measured = try approval_ui.approvalPanelRowsAnyLocale(alloc, request, width);
        var painted_max: u16 = 0;
        for (std.enums.values(i18n.Locale)) |locale| {
            var panel = try approval_ui.ApprovalPanel.init(alloc, request, width, locale);
            defer panel.deinit(alloc);
            painted_max = @max(painted_max, panel.rowCount());
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(alloc);
            for (0..panel.rowCount()) |index| {
                var row = try panel.compose(alloc, approval.projection().?, @intCast(index), .{});
                defer row.deinit(alloc);
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                try bytes.appendSlice(alloc, row.items);
                try bytes.appendSlice(alloc, "\r\n");
            }
            const rows = try testScreenRows(alloc, bytes.items, panel.rowCount() + 1, width);
            defer freeTestScreenRows(alloc, rows);
            var visible: std.ArrayList(u8) = .empty;
            defer visible.deinit(alloc);
            for (rows) |row| for (row) |byte| if (byte != ' ') try visible.append(alloc, byte);
            var wanted: std.ArrayList(u8) = .empty;
            defer wanted.deinit(alloc);
            for (encoded.bytes) |byte| if (byte != ' ') try wanted.append(alloc, byte);
            try std.testing.expect(std.mem.find(u8, visible.items, wanted.items) != null);
        }
        try std.testing.expectEqual(measured, painted_max);

        // Review: every measured command row paints as exactly one row.
        var screen_state = interaction_state.ApprovalScreenState{};
        var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(60, width), true, .{});
        defer rendered.deinit(alloc);
        try std.testing.expect(!rendered.document_scrollable);
        const rows = try testScreenRows(alloc, rendered.bytes, 60, width);
        defer freeTestScreenRows(alloc, rows);
        const first = findTestRow(rows, "  $ printf") orelse return error.TestExpectedEqual;
        var expected = approval_ui.CommandRowIterator.init(encoded.bytes, commandReviewContentWidth(width));
        var count: usize = 0;
        while (try expected.next()) |segment| : (count += 1) {
            try std.testing.expect(std.mem.endsWith(u8, rows[first + count], segment.text));
        }
        try std.testing.expectEqual(@as(usize, try approval_ui.commandRowCount(encoded.bytes, commandReviewContentWidth(width))), count);
        try std.testing.expect(std.mem.find(u8, rows[first + count - 1], "END") != null);
        try std.testing.expectEqual(@as(usize, 0), rows[first + count].len);
    }
}

test "approval review with no row for the action still marks it as hidden" {
    const alloc = std.testing.allocator;
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{ .label = "shell.run printf", .command = "printf '%s\\n' " ++ ("word " ** 20) }));
    // Three choices of which the second wraps take every row of a 40x4 screen.
    var screen_state = interaction_state.ApprovalScreenState{};
    var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(4, 40), true, .{});
    defer rendered.deinit(alloc);
    const rows = try testScreenRows(alloc, rendered.bytes, 4, 40);
    defer freeTestScreenRows(alloc, rows);
    try std.testing.expect(rendered.all_decision_controls_visible);
    try std.testing.expect(std.mem.startsWith(u8, rows[0], cut_above_glyph));
    try std.testing.expect(std.mem.find(u8, rows[0], "1. Yes") != null);
}

test "approval with a very long label keeps its choices on short terminals" {
    const alloc = std.testing.allocator;
    const tool = "mcp_" ++ ("long_tool_name_segment_" ** 8);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, .{
        .label = tool,
        .tool_arguments_preview = "{\"path\":\"README.md\"}",
    }));
    for ([_][2]u16{ .{ 8, 40 }, .{ 12, 60 } }) |size| {
        const layout = testLayout(size[0], size[1]);
        // Too tall to decide inline, so it reviews on the alternate screen.
        try std.testing.expect(try needsScreen(alloc, approval.request.?.view(), layout, 0));
        var screen_state = interaction_state.ApprovalScreenState{};
        var rendered = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, layout, true, .{});
        defer rendered.deinit(alloc);
        try std.testing.expect(rendered.all_decision_controls_visible);
        try std.testing.expect(rendered.document_scrollable);
        const rows = try testScreenRows(alloc, rendered.bytes, size[0], size[1]);
        defer freeTestScreenRows(alloc, rows);
        try std.testing.expect(findTestRow(rows, "1. Yes") != null);
        try std.testing.expect(findTestRow(rows, "3. No") != null);
        try std.testing.expect(findTestRow(rows, "mcp_long_tool_name") != null);

        // Scrolling reaches the end of the action without moving the choices.
        screen_state.scrollDocument(-1_000);
        var scrolled = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, layout, false, .{});
        defer scrolled.deinit(alloc);
        try std.testing.expect(scrolled.all_decision_controls_visible);
        const scrolled_rows = try testScreenRows(alloc, scrolled.bytes, size[0], size[1]);
        defer freeTestScreenRows(alloc, scrolled_rows);
        try std.testing.expect(findTestRow(scrolled_rows, "README.md") != null);
        try std.testing.expect(findTestRow(scrolled_rows, "3. No") != null);
    }
}

test "approval screen routing follows complete command fit and always screens file approvals" {
    const command = "printf '" ++ ("x" ** 160) ++ "'";
    const long_command: permission_request.PermissionRequest = .{
        .label = "shell.run printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx...",
        .command = command,
    };
    try std.testing.expect(!try needsScreen(std.testing.allocator, long_command, testLayout(40, 160), 0));
    try std.testing.expect(try needsScreen(std.testing.allocator, long_command, testLayout(10, 160), 0));

    try std.testing.expect(!try needsScreen(
        std.testing.allocator,
        .{ .label = "shell.run printf short", .command = "printf short" },
        testLayout(24, 80),
        0,
    ));
    try std.testing.expect(try needsScreen(std.testing.allocator, testFileRequest(), testLayout(24, 80), 0));
}

test "subagent file approval renders its bounded preview without a live review" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};

    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    var request = testFileRequest();
    request.origin = .{ .subagent = "approval-child" };
    try std.testing.expect(try approval.syncRequest(alloc, request));
    try std.testing.expect(approval.currentReview() == null);

    var rendered = try paintTest(
        alloc,
        approval.projection().?,
        &screen_state,
        &.{},
        .{},
        testLayout(24, 96),
        true,
        .{},
    );
    defer rendered.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        rendered.bytes,
        "approval-child needs permission",
    ) != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "note.txt") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "changed") != null);
    try std.testing.expect(rendered.file_identity_visible);
    try std.testing.expect(rendered.changed_or_notice_visible);
    try std.testing.expect(rendered.all_decision_controls_visible);
}

test "root file approval opens a loading review before the full review materializes" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const request = testFileRequest();
    try std.testing.expect(try approval.syncRequest(alloc, request));
    try std.testing.expect(approval.currentReview() == null);

    var loading = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(24, 96), true, .{});
    defer loading.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, loading.bytes, "Loading full review") != null);
    try std.testing.expect(std.mem.find(u8, loading.bytes, "changed") != null);
    try std.testing.expect(std.mem.find(u8, loading.bytes, "waiting for full review") != null);
    try std.testing.expect(loading.file_identity_visible);
    try std.testing.expect(loading.all_decision_controls_visible);
    try std.testing.expect(!loading.changed_or_notice_visible);

    var grid = try vt_emulator.Grid.init(alloc, 96, 24);
    defer grid.deinit();
    try grid.feed(loading.bytes);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    var blocked_choice_visible = false;
    var ready_choice_visible = false;
    for (1..25) |row_number| {
        row.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(row_number), &row);
        blocked_choice_visible = blocked_choice_visible or
            std.mem.find(u8, row.items, "❯ ! 1. Yes") != null;
        ready_choice_visible = ready_choice_visible or
            std.mem.find(u8, row.items, "❯ 1. Yes") != null;
    }
    try std.testing.expect(blocked_choice_visible);
    try std.testing.expect(!ready_choice_visible);

    var shell = struct {
        render_requests: render_request.RenderRequestState = .{},
        layout: Layout = testLayout(24, 96),
        terminal_dimensions_invalid: bool = false,
        pending_resize_observation: ?u8 = null,
    }{};
    screen_state.recordScreenCommit(request.id, .{
        .request_id = request.id,
        .request_generation = approval.request_generation,
        .rows = shell.layout.rows,
        .cols = shell.layout.cols,
        .file_identity_visible = loading.file_identity_visible,
        .all_decision_controls_visible = loading.all_decision_controls_visible,
        .changed_or_notice_visible = loading.changed_or_notice_visible,
        .document_scrollable = loading.document_scrollable,
    });
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // Even a commit claiming complete evidence cannot accept partial data.
    screen_state.recordScreenCommit(request.id, .{
        .request_id = request.id,
        .request_generation = approval.request_generation,
        .rows = shell.layout.rows,
        .cols = shell.layout.cols,
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = false,
    });
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));
}

test "root file approval renders and approves the full review after syncReview" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var review = try diff_mod.FileReview.init(alloc, "", "materialized-full-review\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const request = testFileRequest();
    try std.testing.expect(try approval.syncRequest(alloc, request));

    var shell = struct {
        render_requests: render_request.RenderRequestState = .{},
        layout: Layout = testLayout(24, 96),
        terminal_dimensions_invalid: bool = false,
        pending_resize_observation: ?u8 = null,
    }{};
    var loading = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, shell.layout, true, .{});
    defer loading.deinit(alloc);
    screen_state.recordScreenCommit(request.id, .{
        .request_id = request.id,
        .request_generation = approval.request_generation,
        .rows = shell.layout.rows,
        .cols = shell.layout.cols,
        .file_identity_visible = loading.file_identity_visible,
        .all_decision_controls_visible = loading.all_decision_controls_visible,
        .changed_or_notice_visible = loading.changed_or_notice_visible,
        .document_scrollable = loading.document_scrollable,
    });
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // The parent resets screen state before installing the materialized review.
    screen_state.clear();
    try std.testing.expect(approval.syncReview(&review));
    var full = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, shell.layout, true, .{});
    defer full.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, full.bytes, "materialized-full-review") != null);
    try std.testing.expect(std.mem.find(u8, full.bytes, "Loading full review") == null);
    try std.testing.expect(std.mem.find(u8, full.bytes, "waiting for full review") == null);
    try std.testing.expect(full.changed_or_notice_visible);
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    screen_state.recordScreenCommit(request.id, .{
        .request_id = request.id,
        .request_generation = approval.request_generation,
        .rows = shell.layout.rows,
        .cols = shell.layout.cols,
        .file_identity_visible = full.file_identity_visible,
        .all_decision_controls_visible = full.all_decision_controls_visible,
        .changed_or_notice_visible = full.changed_or_notice_visible,
        .document_scrollable = full.document_scrollable,
    });
    try std.testing.expect(fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));
}

test "file approval screen anchors transcript and review at the document tail" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(alloc);
        entries.deinit(alloc);
    }

    var transcript: std.Io.Writer.Allocating = .init(alloc);
    defer transcript.deinit();
    for (1..3001) |line| {
        try transcript.writer.print("approval-history-{d:0>4}\n", .{line});
    }
    try entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .bytes = try transcript.toOwnedSlice(),
        .class = .subagent_status,
    } });

    var review = try diff_mod.FileReview.init(alloc, "", "review-tail\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, testFileRequest()));
    try std.testing.expect(approval.syncReview(&review));

    var tail = try paintTest(alloc, approval.projection().?, &screen_state, entries.items, .{}, testLayout(14, 100), true, .{});
    defer tail.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, tail.bytes, "review-tail") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail.bytes, "approval-history-0001") == null);
    try std.testing.expect(tail.document_scrollable);

    var shell: TestShell = .{ .layout = testLayout(14, 100) };
    recordPaintCommit(&screen_state, &approval, shell.layout, tail);
    try std.testing.expect(fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    screen_state.scrollDocument(10_000);
    var head = try paintTest(alloc, approval.projection().?, &screen_state, entries.items, .{}, testLayout(14, 100), false, .{});
    defer head.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, head.bytes, "approval-history-0001") != null);
    try std.testing.expect(std.mem.indexOf(u8, head.bytes, "review-tail") == null);
    try std.testing.expect(std.mem.indexOf(u8, head.bytes, "Apply this change?") == null);
    try std.testing.expect(!head.file_identity_visible);
    try std.testing.expect(!head.all_decision_controls_visible);
    try std.testing.expect(!head.changed_or_notice_visible);
    recordPaintCommit(&screen_state, &approval, shell.layout, head);
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    screen_state.scrollDocument(-10_000);
    var returned = try paintTest(alloc, approval.projection().?, &screen_state, entries.items, .{}, testLayout(14, 100), false, .{});
    defer returned.deinit(alloc);
    recordPaintCommit(&screen_state, &approval, shell.layout, returned);
    try std.testing.expect(fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));
}

test "large file approval paints a bounded tail before hydrating the full document" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var entries: std.ArrayList(transcript_blocks.TranscriptEntry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(alloc);
        entries.deinit(alloc);
    }

    var transcript: std.ArrayList(u8) = .empty;
    try transcript.appendSlice(alloc, "PROGRESSIVE_TRANSCRIPT_HEAD_SENTINEL ");
    try transcript.appendNTimes(alloc, 't', 128 * 1024);
    try transcript.appendSlice(alloc, "\nPROGRESSIVE_TRANSCRIPT_TAIL_SENTINEL\n");
    try entries.append(alloc, .{ .raw_bytes = .{
        .id = 1,
        .bytes = try transcript.toOwnedSlice(alloc),
        .class = .unknown_raw,
    } });

    var changed: std.ArrayList(u8) = .empty;
    defer changed.deinit(alloc);
    try changed.appendSlice(alloc, "PROGRESSIVE_DIFF_HEAD_SENTINEL ");
    try changed.appendNTimes(alloc, 'd', 128 * 1024);
    try changed.append(alloc, '\n');
    for (1..65) |line| {
        var line_buf: [64]u8 = undefined;
        try changed.appendSlice(
            alloc,
            try std.fmt.bufPrint(&line_buf, "progressive-tail-{d:0>2}\n", .{line}),
        );
    }
    try changed.appendSlice(alloc, "PROGRESSIVE_DIFF_TAIL_SENTINEL\n");

    var review = try diff_mod.FileReview.init(alloc, "", changed.items);
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, testFileRequest()));
    try std.testing.expect(approval.syncReview(&review));

    var first_frame_storage: [64 * 1024]u8 = undefined;
    var first_frame_allocator = std.heap.FixedBufferAllocator.init(&first_frame_storage);
    var first = try paintTest(
        first_frame_allocator.allocator(),
        approval.projection().?,
        &screen_state,
        entries.items,
        .{},
        testLayout(40, 80),
        true,
        .{},
    );
    defer first.deinit(first_frame_allocator.allocator());
    try std.testing.expect(first.needs_full_file_projection);
    try std.testing.expect(std.mem.find(u8, first.bytes, "PROGRESSIVE_DIFF_TAIL_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, first.bytes, "PROGRESSIVE_TRANSCRIPT_HEAD_SENTINEL") == null);
    try std.testing.expect(first.file_identity_visible);
    try std.testing.expect(first.all_decision_controls_visible);
    try std.testing.expect(first.changed_or_notice_visible);

    screen_state.scrollDocument(std.math.maxInt(i32));
    var hydrated = try paintTest(
        alloc,
        approval.projection().?,
        &screen_state,
        entries.items,
        .{},
        testLayout(40, 80),
        false,
        .{},
    );
    defer hydrated.deinit(alloc);
    try std.testing.expect(!hydrated.needs_full_file_projection);
    try std.testing.expect(std.mem.find(u8, hydrated.bytes, "PROGRESSIVE_TRANSCRIPT_HEAD_SENTINEL") != null);
}

test "transcript document layout keeps sparse checkpoints for large histories" {
    const alloc = std.testing.allocator;
    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(alloc);
    for (0..50_000) |_| try transcript.appendSlice(alloc, "history row\n");

    var layout_storage: [64 * 1024]u8 = undefined;
    var layout_allocator = std.heap.FixedBufferAllocator.init(&layout_storage);
    const document = try TranscriptDocumentLayout.init(
        layout_allocator.allocator(),
        transcript.items,
        80,
    );
    defer document.deinit(layout_allocator.allocator());
    try std.testing.expectEqual(@as(usize, 50_000), document.total_rows);
    try std.testing.expect(document.checkpoints.len < 1_000);
}

test "file approval top-aligns a fitting welcome document and clears below" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    const welcome = try ui_render.welcomeMessage(alloc, .en);
    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = welcome,
            .class = .welcome,
        } },
    };
    defer entries[0].deinit(alloc);

    var previous_review = try diff_mod.FileReview.init(
        alloc,
        "",
        "stale-01\nstale-02\nstale-03\nstale-04\nstale-05\nstale-06\nstale-07\nstale-08\nstale-09\nstale-10\nstale-11\nstale-12\n",
    );
    defer previous_review.deinit(alloc);
    var review = try diff_mod.FileReview.init(alloc, "", "short review\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, testFileRequest()));

    var grid = try vt_emulator.Grid.init(alloc, 80, 24);
    defer grid.deinit();
    try std.testing.expect(approval.syncReview(&previous_review));
    var previous = try paintTest(alloc, approval.projection().?, &screen_state, &entries, .{}, testLayout(24, 80), true, .{});
    defer previous.deinit(alloc);
    try grid.feed(previous.bytes);

    try std.testing.expect(approval.syncReview(&review));
    var screen = try paintTest(alloc, approval.projection().?, &screen_state, &entries, .{}, testLayout(24, 80), false, .{});
    defer screen.deinit(alloc);
    try grid.feed(screen.bytes);

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try grid.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("reirin " ++ @import("build_options").version, row.items);
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(2, &row);
    try std.testing.expect(std.mem.indexOf(u8, row.items, "Type a request below to get started.") != null);

    const transcript_divider = grid.cellAt(5, 1) orelse return error.TestMissingTranscriptDivider;
    try std.testing.expectEqual(@as(u21, 0x2500), transcript_divider.codepoint);

    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(6, &row);
    try std.testing.expect(std.mem.indexOf(u8, row.items, "Permission needed") != null);

    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(9, &row);
    try std.testing.expect(std.mem.indexOf(u8, row.items, "+ short review") != null);

    const approval_divider = grid.cellAt(10, 1) orelse return error.TestMissingApprovalDivider;
    try std.testing.expectEqual(@as(u21, 0x2504), approval_divider.codepoint);

    const bottom_divider = grid.cellAt(17, 1) orelse return error.TestMissingBottomDivider;
    try std.testing.expectEqual(@as(u21, 0x2500), bottom_divider.codepoint);

    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(18, &row);
    try std.testing.expect(std.mem.indexOf(u8, row.items, "1–3 choose") != null);
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(19, &row);
    try std.testing.expectEqualStrings("", row.items);
    row.clearRetainingCapacity();
    try grid.rowTextTrimmed(24, &row);
    try std.testing.expectEqualStrings("", row.items);
}

test "file approval transcript viewport resumes styled links without leaking into review chrome" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    const linked = "\x1b[1m\x1b]8;;https://example.com\x1b\\styled-link-continuation-marker\x1b]8;;\x1b\\\x1b[0m";
    const owned_linked = try alloc.dupe(u8, linked);
    var entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = owned_linked,
            .class = .unknown_raw,
        } },
    };
    defer entries[0].deinit(alloc);

    var review = try diff_mod.FileReview.init(alloc, "", "x\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, testFileRequest()));
    try std.testing.expect(approval.syncReview(&review));

    var screen = try paintTest(alloc, approval.projection().?, &screen_state, &entries, .{}, testLayout(17, 12), true, .{});
    defer screen.deinit(alloc);

    var grid = try vt_emulator.Grid.init(alloc, 12, 17);
    defer grid.deinit();
    try grid.feed(screen.bytes);

    const continuation = grid.cellAt(1, 1) orelse return error.TestMissingContinuation;
    const review_cell = grid.cellAt(8, 1) orelse return error.TestMissingReviewCell;
    const footer_cell = grid.cellAt(9, 1) orelse return error.TestMissingFooterCell;
    try std.testing.expect(continuation.style.flags.bold);
    try std.testing.expect(continuation.style.hyperlink_id != 0);
    try std.testing.expectEqualStrings(
        "https://example.com",
        grid.hyperlinkUrl(continuation.style.hyperlink_id).?,
    );

    var review_row: std.ArrayList(u8) = .empty;
    defer review_row.deinit(alloc);
    try grid.rowTextTrimmed(8, &review_row);
    try std.testing.expect(std.mem.indexOf(u8, review_row.items, "+ x") != null);
    try std.testing.expectEqual(@as(u32, 0), review_cell.style.hyperlink_id);

    try std.testing.expectEqual(@as(u32, 0), footer_cell.style.hyperlink_id);
}

test "file approval screen wraps changed source without omitting bytes" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var review = try diff_mod.FileReview.init(alloc, "", "abcdefgh\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    try std.testing.expect(try approval.syncRequest(alloc, testFileRequest()));
    try std.testing.expect(approval.syncReview(&review));

    var first = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(12, 12), true, .{});
    defer first.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, first.bytes, "gh") != null);

    screen_state.scrollDocument(3);
    var last = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(12, 12), false, .{});
    defer last.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, last.bytes, "ab") != null);
}

test "file approval readiness requires a settled matching commit that observed a change" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    var review = try diff_mod.FileReview.init(alloc, "", "changed\n");
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const request = testFileRequest();
    try std.testing.expect(try approval.syncRequest(alloc, request));
    try std.testing.expect(approval.syncReview(&review));

    var shell: TestShell = .{};
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // A commit that saw the change but not the identity and controls is not enough.
    recordPaintCommit(&screen_state, &approval, shell.layout, .{
        .file_identity_visible = false,
        .all_decision_controls_visible = false,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // The earlier observation of the change carries over to the same request.
    recordPaintCommit(&screen_state, &approval, shell.layout, .{
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = true,
    });
    try std.testing.expect(fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // Any stale commit field or a pending resize withdraws readiness.
    const committed = screen_state.screen_commit.?;
    for (0..4) |mismatch| {
        var stale = committed;
        switch (mismatch) {
            0 => stale.request_id += 1,
            1 => stale.request_generation += 1,
            2 => stale.rows += 1,
            3 => stale.cols += 1,
            else => unreachable,
        }
        screen_state.screen_commit = stale;
        try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));
    }
    screen_state.screen_commit = committed;
    shell.render_requests.request(.resize);
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, approval.projection().?, &screen_state));

    // A replacement request cannot inherit the earlier observation.
    var replacement = testFileRequest();
    replacement.id += 1;
    try std.testing.expect(try approval.syncRequest(alloc, replacement));
    screen_state.clear();
    try std.testing.expect(approval.syncReview(&review));
    var settled: TestShell = .{};
    recordPaintCommit(&screen_state, &approval, settled.layout, .{
        .file_identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = true,
    });
    try std.testing.expect(!fileApprovalAffirmativeReady(&settled, approval.projection().?, &screen_state));
}

test "file approval renders controls ready after inspecting a changed row" {
    const alloc = std.testing.allocator;
    var screen_state = interaction_state.ApprovalScreenState{};
    const before =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "old\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";
    const after =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "new\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";
    var review = try diff_mod.FileReview.init(alloc, before, after);
    defer review.deinit(alloc);
    var approval = approval_prompt.ApprovalPrompt{};
    defer approval.deinit(alloc);
    const request = testFileRequest();
    try std.testing.expect(try approval.syncRequest(alloc, request));
    try std.testing.expect(approval.syncReview(&review));
    screen_state.recordScreenCommit(approval.request.?.id, .{
        .request_id = request.id,
        .request_generation = approval.request_generation,
        .rows = 13,
        .cols = 80,
        .file_identity_visible = false,
        .all_decision_controls_visible = false,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
    });

    var screen = try paintTest(alloc, approval.projection().?, &screen_state, &.{}, .{}, testLayout(13, 80), true, .{});
    defer screen.deinit(alloc);
    try std.testing.expect(!screen.changed_or_notice_visible);

    var grid = try vt_emulator.Grid.init(alloc, 80, 13);
    defer grid.deinit();
    try grid.feed(screen.bytes);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    var ready_choice_visible = false;
    var blocked_choice_visible = false;
    for (1..14) |row_number| {
        row.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(row_number), &row);
        ready_choice_visible = ready_choice_visible or
            std.mem.indexOf(u8, row.items, "❯ 1. Yes") != null;
        blocked_choice_visible = blocked_choice_visible or
            std.mem.indexOf(u8, row.items, "❯ ! 1. Yes") != null;
    }
    try std.testing.expect(ready_choice_visible);
    try std.testing.expect(!blocked_choice_visible);
}
