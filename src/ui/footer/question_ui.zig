const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const question_freeform_layout = @import("question_freeform_layout.zig");
const selection_motion = @import("selection_motion.zig");
const paper = @import("paper.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const localized_text = @import("../../core/i18n/localized_text.zig");

const Allocator = std.mem.Allocator;

const option_inset = paper.sheet_inset;

comptime {
    std.debug.assert(option_inset + paper.SelectionRow.caret_cells == question_freeform_layout.option_row_indent.len);
}

pub fn interactionHintMinimumWidth(locale: i18n.Locale) usize {
    const messages = i18n.ui_footer;
    return paper.sheet_inset + paper.KeyHintRail.narrow_gap +
        display_width.visibleWidth(messages.text(locale, .hint_enter_answer)) +
        display_width.visibleWidth(messages.text(locale, .hint_esc_cancel));
}

pub fn writeInteractionHint(row: *paper.RowBuilder, projection: question_prompt.Projection, locale: i18n.Locale, show_counter: bool) !void {
    const messages = i18n.ui_footer;
    const Group = paper.KeyHintRail.KeyGroup;
    var groups: [6]Group = undefined;
    var count: usize = 0;
    var option_buf: [48]u8 = undefined;
    if (projection.isFreeformSelected()) {
        groups[0] = Group.fromText(messages.text(locale, .hint_type_answer));
        groups[1] = Group.fromText(messages.text(locale, .hint_cursor));
        groups[2] = Group.fromText(messages.text(locale, .hint_shift_options));
        count = 3;
    } else {
        const option_count = if (projection.current_entry) |entry| entry.options.len else 0;
        if (option_count > 0) {
            groups[0] = Group.fromText(messages.bufPrint(&option_buf, locale, .hint_choose_now, .{option_count}) catch unreachable);
            count = 1;
        }
        groups[count] = Group.fromText(messages.text(locale, .hint_options));
        count += 1;
    }
    if (projection.entry_count > 1) {
        groups[count] = Group.fromText(messages.text(locale, .hint_tab_questions));
        count += 1;
    }
    groups[count] = Group.fromText(messages.text(locale, .hint_enter_answer));
    groups[count + 1] = Group.fromText(messages.text(locale, .hint_esc_cancel));

    var counter_buf: [64]u8 = undefined;
    const counter = if (show_counter and projection.entry_count > 1)
        messages.bufPrint(&counter_buf, locale, .question_d_of_d, .{ projection.current_index + 1, projection.entry_count }) catch unreachable
    else
        "";
    try (paper.KeyHintRail{
        .groups = groups[0 .. count + 2],
        .drop_leading = true,
        .keep = 2,
        .right = if (counter.len > 0) .{ .text = counter } else null,
    }).write(row);
}

pub fn questionPanelRowCount(
    projection: question_prompt.Projection,
    row_budget: usize,
    locale: i18n.Locale,
) u16 {
    var mask_buf: MaskBuffer = undefined;
    const entry = maskedEntry(projection.current_entry orelse return 1, &mask_buf);
    const question_width = questionTextWidth(row_budget);
    // One blank row separates the question from its options; the footer's
    // own gap row separates the options from the hint row.
    var count: usize = 1 + wrappedTextLineCount(entry.question, question_width, question_width);
    if (projection.background_owner and projection.root_turn_id != 0) {
        var owner_buf: [160]u8 = undefined;
        const owner = requestOwnerLabel(&owner_buf, projection.root_turn_id, projection.request_id, locale);
        count +|= wrappedTextLineCount(owner, question_width, question_width);
    }
    const side = sideDescriptions(entry, row_budget, locale);
    for (entry.options, 0..) |opt, index| {
        count +|= questionOptionLineCount(entry, opt, index, row_budget, side, locale);
    }
    return @intCast(@min(count, std.math.maxInt(u16)));
}

const mask_bullet = "•";
const max_mask_bullets = 48;
const MaskBuffer = [max_mask_bullets * mask_bullet.len]u8;

/// Masked input shows one bullet per character (capped), never its bytes.
fn maskedEntry(entry: question_prompt.EntryProjection, buf: *MaskBuffer) question_prompt.EntryProjection {
    if (!entry.masked) return entry;
    const buffer = entry.freeform_buffer;
    const cursor = @min(entry.freeform_cursor, buffer.len);
    const total = @min(std.unicode.utf8CountCodepoints(buffer) catch buffer.len, max_mask_bullets);
    const before = @min(std.unicode.utf8CountCodepoints(buffer[0..cursor]) catch cursor, max_mask_bullets);
    for (0..total) |index| @memcpy(buf[index * mask_bullet.len ..][0..mask_bullet.len], mask_bullet);
    var masked = entry;
    masked.freeform_buffer = buf[0 .. total * mask_bullet.len];
    masked.freeform_cursor = before * mask_bullet.len;
    return masked;
}

pub fn nextPanelLine(text: []const u8, start: *usize) []const u8 {
    if (start.* >= text.len) return "";
    var line_end = start.*;
    while (line_end < text.len and text[line_end] != '\n') : (line_end += 1) {}
    const line = text[start.*..line_end];
    start.* = if (line_end < text.len) line_end + 1 else text.len;
    return line;
}

pub fn composeQuestionPanelText(
    alloc: Allocator,
    projection: question_prompt.Projection,
    cols: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) ![]u8 {
    const row_budget: usize = cols;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    var mask_buf: MaskBuffer = undefined;
    const entry = maskedEntry(projection.current_entry orelse {
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    }, &mask_buf);

    // Background owner attribution shares the existing panel, never a second
    // modal; foreground questions keep their ordinary panel.
    if (projection.background_owner and projection.root_turn_id != 0) {
        var owner_buf: [160]u8 = undefined;
        const owner_style = shared_theme.roleStyle(.secondary);
        try writeQuestionPanelQuestion(&out.writer, requestOwnerLabel(&owner_buf, projection.root_turn_id, projection.request_id, locale), row_budget, owner_style, owner_style);
    }
    try writeQuestionPanelQuestion(&out.writer, entry.question, row_budget, shared_theme.roleStyle(.primary), shared_theme.roleStyle(.secondary));
    try out.writer.writeByte('\n');

    const side = sideDescriptions(entry, row_budget, locale);
    for (entry.options, 0..) |opt, j| {
        try writeQuestionPanelOptionLine(&out.writer, entry, opt, j, row_budget, side, locale, tint);
    }

    return out.toOwnedSlice();
}

fn requestOwnerLabel(buffer: []u8, root_turn_id: u64, request_id: u64, locale: i18n.Locale) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    i18n.ui_approval.format(&writer, locale, .request_owner, .{ root_turn_id, request_id }) catch unreachable;
    return writer.buffered();
}

/// The question's first line is the region's primary text; any explanation
/// lines after a hard break stay secondary so the selected choice remains the
/// one emphasized element.
fn writeQuestionPanelQuestion(
    writer: *std.Io.Writer,
    question: []const u8,
    row_budget: usize,
    lead_style: []const u8,
    detail_style: []const u8,
) !void {
    const content_width = questionTextWidth(row_budget);
    var style = lead_style;
    var start: usize = 0;
    var first = true;
    while (first or start < question.len) {
        const line = if (question.len == 0)
            WrappedTextLine{ .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(question, start, content_width);
        var row: paper.RowBuilder = .init(writer, row_budget);
        try row.inset(paper.sheet_inset);
        try row.appendRawStyle(style, question[start..line.content_end]);
        try writer.writeByte('\n');
        if (question.len == 0) break;
        if (line.content_end < question.len and question[line.content_end] == '\n') style = detail_style;
        first = false;
        start = line.next_start;
    }
}

fn questionTextWidth(row_budget: usize) usize {
    return @max(row_budget -| paper.sheet_inset, 1);
}

fn writeQuestionPanelOptionLine(
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
    index: usize,
    row_budget: usize,
    side: bool,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !void {
    var ordinal_buf: [24]u8 = undefined;
    const selection: paper.SelectionRow = .{
        .selected = index == entry.choice_index,
        .prefix = question_freeform_layout.formatOrdinal(&ordinal_buf, index),
        .row_index = index,
        .tint = tint,
    };
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const option_style = selection.labelStyle(&style_buf);
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);

    if (selection.selected and opt.is_freeform_slot) {
        try writeSelectedFreeformOptionLines(writer, entry, selection, prefix_width, row_budget, option_style);
        return;
    }

    const label = questionOptionLabel(entry, opt, locale);
    const description = opt.description orelse "";
    const has_description = description.len > 0;
    const description_col = if (has_description and side) questionDescriptionColumn(row_budget) else 0;
    const widths = questionOptionLabelWidths(index, row_budget, description_col);

    if (description_col > 0) {
        const description_width = @max(row_budget -| description_col, 1);
        const description_indent = description_col - 1;
        var label_start: usize = 0;
        var description_start: usize = 0;
        var row_index: usize = 0;
        while (row_index == 0 or label_start < label.len or description_start < description.len) : (row_index += 1) {
            const label_available = row_index == 0 or label_start < label.len;
            const label_line = if (!label_available or label.len == 0)
                WrappedTextLine{ .content_end = label_start, .next_start = label_start }
            else
                nextWrappedTextLine(label, label_start, if (row_index == 0) widths.first else widths.continuation);
            const description_available = description_start < description.len;
            const description_line = if (description_available)
                nextWrappedTextLine(description, description_start, description_width)
            else
                WrappedTextLine{ .content_end = description_start, .next_start = description_start };

            var row: paper.RowBuilder = .init(writer, row_budget);
            if (row_index == 0) {
                try row.inset(option_inset);
                try selection.writeLead(&row);
            } else try row.inset(prefix_width);
            if (label_available) try row.appendRawStyle(option_style, label[label_start..label_line.content_end]);
            if (description_available) {
                try row.padToColumn(@max(row.column + 1, description_indent));
                try row.appendRole(.muted, description[description_start..description_line.content_end]);
            }
            try writer.writeByte('\n');

            if (label_available) label_start = label_line.next_start;
            if (description_available) description_start = description_line.next_start;
        }
        return;
    }

    var start: usize = 0;
    var first = true;
    while (first or start < label.len) {
        const line = if (label.len == 0)
            WrappedTextLine{ .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(label, start, if (first) widths.first else widths.continuation);

        var row: paper.RowBuilder = .init(writer, row_budget);
        if (first) {
            try row.inset(option_inset);
            try selection.writeLead(&row);
        } else try row.inset(prefix_width);
        try row.appendRawStyle(option_style, label[start..line.content_end]);
        try writer.writeByte('\n');
        if (label.len == 0) break;
        first = false;
        start = line.next_start;
    }

    if (has_description) {
        const description_width = @max(row_budget -| prefix_width, 1);
        var description_start: usize = 0;
        while (description_start < description.len) {
            const line = nextWrappedTextLine(description, description_start, description_width);
            var row: paper.RowBuilder = .init(writer, row_budget);
            try row.inset(prefix_width);
            try row.appendRole(.muted, description[description_start..line.content_end]);
            try writer.writeByte('\n');
            description_start = line.next_start;
        }
    }
}

fn questionOptionLineCount(
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
    index: usize,
    row_budget: usize,
    side: bool,
    locale: i18n.Locale,
) usize {
    if (index == entry.choice_index and opt.is_freeform_slot) {
        return question_freeform_layout.lineCount(
            entry.freeform_buffer,
            entry.freeform_cursor,
            question_freeform_layout.contentWidth(entry.choice_index, row_budget),
        );
    }

    const description = opt.description orelse "";
    const has_description = description.len > 0;
    const description_col = if (has_description and side) questionDescriptionColumn(row_budget) else 0;
    const widths = questionOptionLabelWidths(index, row_budget, description_col);
    const label_lines = wrappedTextLineCount(questionOptionLabel(entry, opt, locale), widths.first, widths.continuation);
    if (!has_description) return label_lines;

    const description_width = if (description_col > 0)
        @max(row_budget -| description_col, 1)
    else
        @max(row_budget -| question_freeform_layout.optionPrefixWidth(index), 1);
    const description_lines = wrappedTextLineCount(description, description_width, description_width);
    return if (description_col > 0)
        @max(label_lines, description_lines)
    else
        label_lines +| description_lines;
}

/// Descriptions sit in a side column only while every described label still
/// breaks between words there; one label that would split mid-word stacks the
/// whole entry's descriptions under their labels instead.
fn sideDescriptions(entry: question_prompt.EntryProjection, row_budget: usize, locale: i18n.Locale) bool {
    const description_col = questionDescriptionColumn(row_budget);
    if (description_col == 0) return false;
    for (entry.options, 0..) |opt, index| {
        const description: []const u8 = opt.description orelse "";
        if (description.len == 0) continue;
        const label_width = questionOptionLabelWidths(index, row_budget, description_col).first;
        var words = std.mem.tokenizeAny(u8, questionOptionLabel(entry, opt, locale), " \t\n");
        while (words.next()) |word| {
            if (display_width.visibleWidth(word) > label_width) return false;
        }
    }
    return true;
}

fn questionOptionLabel(
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
    locale: i18n.Locale,
) []const u8 {
    if (!opt.is_freeform_slot) return opt.label;
    if (entry.freeform_buffer.len > 0) return entry.freeform_buffer;
    // Translate only host-owned synthetic slots, never model option labels.
    if (std.mem.eql(u8, opt.label, question_prompt.freeform_option_label)) return i18n.ui_approval.text(locale, .question_other);
    if (std.mem.eql(u8, opt.label, "Submit value")) return i18n.ui_approval.text(locale, .question_submit_value);
    return opt.label;
}

const QuestionOptionLabelWidths = struct {
    first: usize,
    continuation: usize,
};

fn questionOptionLabelWidths(
    index: usize,
    row_budget: usize,
    description_col: usize,
) QuestionOptionLabelWidths {
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);
    const label_end = if (description_col > prefix_width + 2) description_col - 2 else row_budget;
    const first = @max(label_end -| prefix_width, 1);
    return .{
        .first = first,
        .continuation = if (description_col > 0)
            first
        else
            @max(row_budget -| prefix_width, 1),
    };
}

const WrappedTextLine = struct {
    content_end: usize,
    next_start: usize,
};

fn wrappedTextLineCount(text: []const u8, first_width: usize, continuation_width: usize) usize {
    if (text.len == 0) return 1;

    var count: usize = 0;
    var start: usize = 0;
    while (start < text.len) : (count += 1) {
        const line = nextWrappedTextLine(text, start, if (count == 0) first_width else continuation_width);
        start = line.next_start;
    }
    return count;
}

fn nextWrappedTextLine(text: []const u8, start: usize, content_width: usize) WrappedTextLine {
    if (start >= text.len) return .{ .content_end = text.len, .next_start = text.len };

    const newline = std.mem.findScalar(u8, text[start..], '\n');
    const segment_end = if (newline) |relative| start + relative else text.len;
    const segment = text[start..segment_end];
    const prefix = display_width.wrapCutIgnoringAnsi(segment, content_width);
    if (prefix.len < segment.len) {
        if (prefix.len > 0) {
            const content_end = start + prefix.len;
            var next_start = content_end;
            while (next_start < segment_end and
                (text[next_start] == ' ' or text[next_start] == '\t'))
            {
                next_start += 1;
            }
            return .{ .content_end = content_end, .next_start = next_start };
        }

        const unit = display_width.displayUnitAt(text, start);
        const end = @min(start + unit.byte_len, segment_end);
        return .{ .content_end = end, .next_start = end };
    }

    return .{
        .content_end = segment_end,
        .next_start = if (segment_end < text.len) segment_end + 1 else segment_end,
    };
}

fn writeSelectedFreeformOptionLines(
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    selection: paper.SelectionRow,
    prefix_width: usize,
    row_budget: usize,
    selected_style: []const u8,
) !void {
    const reverse = "\x1b[7m";
    const buffer = entry.freeform_buffer;
    const cursor = question_freeform_layout.normalizedCursor(buffer, entry.freeform_cursor);
    const content_width = question_freeform_layout.contentWidth(entry.choice_index, row_budget);
    const style = if (shared_theme.colorEnabled()) selected_style else "";

    var lead: paper.RowBuilder = .init(writer, row_budget);
    try lead.inset(option_inset);
    try selection.writeLead(&lead);
    if (buffer.len == 0) {
        try writer.writeAll(reverse);
        try writer.writeByte(' ');
        try writer.writeAll(paper.reset_style);
        try writer.writeByte('\n');
        return;
    }

    var start: usize = 0;
    var first = true;
    var last_width: usize = 0;
    var trailing_hard_break = false;
    while (start < buffer.len) {
        const line = question_freeform_layout.nextLine(buffer, start, content_width);
        const end = line.content_end;
        last_width = display_width.visibleWidth(buffer[start..end]);
        trailing_hard_break = line.hard_break and line.next_start == buffer.len;

        if (!first) try writer.splatByteAll(' ', prefix_width);
        try writer.writeAll(style);

        if (cursor >= start and cursor < end) {
            try writer.writeAll(buffer[start..cursor]);
            try writer.writeAll(paper.reset_style);
            try writer.writeAll(reverse);
            const cursor_unit = display_width.displayUnitAt(buffer, cursor);
            const cursor_end = @min(cursor + cursor_unit.byte_len, end);
            try writer.writeAll(buffer[cursor..cursor_end]);
            try writer.writeAll(paper.reset_style);
            if (cursor_end < end) {
                try writer.writeAll(style);
                try writer.writeAll(buffer[cursor_end..end]);
            }
        } else {
            try writer.writeAll(buffer[start..end]);
        }

        if (cursor == end and line.hard_break) {
            try writer.writeAll(paper.reset_style);
            try writer.writeAll(reverse);
            try writer.writeByte(' ');
        } else if (line.next_start == buffer.len and !line.hard_break and cursor == buffer.len and last_width < content_width) {
            try writer.writeAll(paper.reset_style);
            try writer.writeAll(reverse);
            try writer.writeByte(' ');
        }
        try writer.writeAll(paper.reset_style);
        try writer.writeByte('\n');

        first = false;
        start = line.next_start;
    }

    if (trailing_hard_break or (cursor == buffer.len and last_width == content_width)) {
        try writer.splatByteAll(' ', prefix_width);
        try writer.writeAll(reverse);
        try writer.writeByte(' ');
        try writer.writeAll(paper.reset_style);
        try writer.writeByte('\n');
    }
}

fn questionDescriptionColumn(row_budget: usize) usize {
    if (row_budget >= 72) return 38;
    if (row_budget >= 52) return 30;
    return 0;
}

/// Terminal block rendered after an entire question batch resolves.
/// All answered → each question behind a `?` glyph with the chosen answer
/// behind `→` beneath it. Cancelled → single `■ Cancelled\n`.
/// Host labels stay catalog messages so every viewer renders its own locale;
/// question and answer text is external and stays literal. The caller owns
/// the result and releases it with `deinit(alloc)`.
pub fn composeQuestionResolutionsText(
    alloc: Allocator,
    prompt: *const question_prompt.QuestionPrompt,
    cancelled: bool,
    cols: u16,
) !localized_text.LocalizedText {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parts: std.ArrayList(localized_text.LocalizedText) = .empty;
    if (prompt.background_owner and prompt.root_turn_id != 0) {
        const owner = try scratch.dupe(localized_text.Arg, &.{ .{ .unsigned = prompt.root_turn_id }, .{ .unsigned = prompt.request_id } });
        try parts.appendSlice(scratch, &.{
            .{ .literal = try std.mem.concat(scratch, u8, &.{ "  ", shared_theme.roleStyle(.secondary) }) },
            localized_text.format(.ui_approval, "request_owner", owner),
            .{ .literal = paper.reset_style ++ "\n" },
        });
    }
    if (cancelled) {
        try parts.appendSlice(scratch, &.{
            .{ .literal = try std.mem.concat(scratch, u8, &.{ shared_theme.roleStyle(.err), "■", paper.reset_style }) },
            localized_text.text(.ui_approval, "question_cancelled"),
            .{ .literal = "\n" },
        });
    } else {
        var answers: std.Io.Writer.Allocating = .init(scratch);
        for (prompt.entries.items) |entry| {
            try writeQuestionAnswerResolution(&answers.writer, entry.question, entry.answer orelse "", cols);
        }
        try parts.append(scratch, .{ .literal = answers.written() });
    }
    const text: localized_text.LocalizedText = .{ .concat = parts.items };
    return text.clone(alloc);
}

/// Terminal block rendered after a completed question batch resolves.
/// The answer pairs are borrowed and must outlive this call.
pub fn composeResolvedQuestionAnswers(
    alloc: Allocator,
    answers: []const types.QuestionAnswer,
    cols: u16,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    for (answers) |answer| {
        try writeQuestionAnswerResolution(&out.writer, answer.question, answer.answer, cols);
    }

    return out.toOwnedSlice();
}

const resolution_question_glyph = "? ";
const resolution_answer_glyph = "→ ";
const resolution_question_indent = "  ";
const resolution_answer_indent = "    ";

fn writeQuestionAnswerResolution(
    writer: *std.Io.Writer,
    question: []const u8,
    answer: []const u8,
    cols: u16,
) !void {
    // Attribution rides on glyphs, so it survives grayscale and NO_COLOR:
    // `?` marks the question reirin asked, `→` the answer the user chose,
    // nested one step deeper. Neither reads as assistant prose.
    try writeResolutionField(writer, "", resolution_question_glyph, resolution_question_indent, question, cols, shared_theme.roleStyle(.secondary));
    try writeResolutionField(writer, resolution_question_indent, resolution_answer_glyph, resolution_answer_indent, answer, cols, shared_theme.roleStyle(.primary));
}

// Wraps like the main transcript: soft wrap at word boundaries inside each
// hard line, with continuation rows hanging under the field's first text
// column. Long fields never trail off with an ellipsis.
fn writeResolutionField(
    writer: *std.Io.Writer,
    inset: []const u8,
    glyph: []const u8,
    continuation_prefix: []const u8,
    text: []const u8,
    cols: u16,
    style: []const u8,
) !void {
    const first_width = display_width.visibleWidth(inset) + display_width.visibleWidth(glyph);
    var start: usize = 0;
    var first = true;
    while (first or start < text.len) {
        const prefix_width = if (first) first_width else display_width.visibleWidth(continuation_prefix);
        const line = nextWrappedTextLine(text, start, @max(@as(usize, cols) -| prefix_width, 1));

        if (first) {
            try writer.writeAll(inset);
            try writer.writeAll(shared_theme.roleStyle(.muted));
            try writer.writeAll(glyph);
            try writer.writeAll(paper.reset_style);
        } else {
            try writer.writeAll(continuation_prefix);
        }
        try writer.writeAll(style);
        try writer.writeAll(text[start..line.content_end]);
        try writer.writeAll(paper.reset_style);
        try writer.writeByte('\n');

        if (text.len == 0) break;
        first = false;
        start = line.next_start;
    }
}

test "question resolutions keep host labels semantic and answers literal" {
    const alloc = std.testing.allocator;
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(alloc);
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Ship it?", .options = &options }};
    try prompt.syncFrom(alloc, &entries);
    prompt.background_owner = true;
    prompt.root_turn_id = 7;
    prompt.request_id = 3;

    const cancelled = try composeQuestionResolutionsText(alloc, &prompt, true, 40);
    defer cancelled.deinit(alloc);
    for (std.meta.tags(i18n.Locale)) |locale| {
        const rendered = try cancelled.render(alloc, locale);
        defer alloc.free(rendered);
        var owner_buf: [160]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, rendered, requestOwnerLabel(&owner_buf, 7, 3, locale)) != null);
        const cancelled_label = i18n.ui_approval.text(locale, .question_cancelled);
        try std.testing.expect(std.mem.endsWith(u8, rendered, "\n"));
        try std.testing.expect(std.mem.endsWith(u8, rendered[0 .. rendered.len - 1], cancelled_label));
    }

    const answered = try composeQuestionResolutionsText(alloc, &prompt, false, 40);
    defer answered.deinit(alloc);
    for (std.meta.tags(i18n.Locale)) |locale| {
        const rendered = try answered.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, resolution_question_glyph) != null);
        try std.testing.expect(std.mem.find(u8, rendered, "Ship it?") != null);
    }
}

test "long question text wraps into measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Run tests", .description = null },
        .{ .label = "Skip tests", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{
            .question = "Which verification steps should run before this branch is pushed?",
            .options = &options,
        },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 42;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, .en, .{});
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.find(u8, text, "Which verification steps should run") != null);
    try expectVisibleIndentBefore(text, "before this branch is pushed?", 2);
    try std.testing.expect(std.mem.find(u8, text, "Which verification steps should run…") == null);
    try expectQuestionPanelRowsMatch(&prompt, width);
}

fn expectQuestionPanelRowsMatch(
    prompt: *const question_prompt.QuestionPrompt,
    width: u16,
) !void {
    const projection = prompt.projection().?;
    const text = try composeQuestionPanelText(std.testing.allocator, projection, width, .en, .{});
    defer std.testing.allocator.free(text);

    var line_start: usize = 0;
    var serialized_rows: u16 = 0;
    while (line_start < text.len) {
        _ = nextPanelLine(text, &line_start);
        serialized_rows += 1;
    }

    const measured_rows = questionPanelRowCount(projection, width, .en);
    try std.testing.expectEqual(serialized_rows, measured_rows);
}

test "resolved multiline question fields keep every row inside the transcript rail" {
    const answers = [_]types.QuestionAnswer{.{
        .question = "Choose one\ncarefully",
        .answer = "line-one\nline-two\nline-three",
    }};
    const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, 60);
    defer std.testing.allocator.free(text);

    // Glyphs attribute the rows without SGR: `?` leads the question at the
    // transcript's glyph slot, `→` leads the answer one step deeper.
    try expectVisibleIndentBefore(text, "?", 0);
    try expectVisibleIndentBefore(text, "Choose one", 2);
    try expectVisibleIndentBefore(text, "carefully", 2);
    try expectVisibleIndentBefore(text, "→", 2);
    try expectVisibleIndentBefore(text, "line-one", 4);
    try expectVisibleIndentBefore(text, "line-two", 4);
    try expectVisibleIndentBefore(text, "line-three", 4);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "?"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "→"));
}

test "resolved long question and answer wrap into hanging continuation rows" {
    const answers = [_]types.QuestionAnswer{.{
        .question = "Should the background summary cover only the assistant's written reply, or its entire completed turn including tool calls and results?",
        .answer = "Cover the entire completed turn including tool calls and results while keeping the latest user context visible",
    }};
    const width: u16 = 40;
    const text = try composeResolvedQuestionAnswers(std.testing.allocator, &answers, width);
    defer std.testing.allocator.free(text);

    // Nothing trails off: every word survives and no ellipsis is emitted.
    try std.testing.expect(std.mem.find(u8, text, "…") == null);
    try std.testing.expect(std.mem.find(u8, text, "results?") != null);
    try std.testing.expect(std.mem.find(u8, text, "context visible") != null);

    // Question continuations hang under the question text, answer
    // continuations under the answer text.
    try expectVisibleIndentBefore(text, "Should the background", 2);
    try expectVisibleIndentBefore(text, "Cover the entire", 4);
    var in_answer = false;
    var continuations: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
        const visible = display_width.prefixByWidthIgnoringAnsi(line, width);
        if (visible.len == 0) continue;
        if (std.mem.find(u8, line, "→ ") != null) {
            in_answer = true;
            continue;
        }
        if (std.mem.find(u8, line, "? ") != null and !in_answer) continue;
        const stripped = std.mem.trimStart(u8, line, " ");
        const indent = line.len - stripped.len;
        try std.testing.expectEqual(@as(usize, if (in_answer) 4 else 2), indent);
        continuations += 1;
    }
    try std.testing.expect(in_answer);
    try std.testing.expect(continuations >= 2);
}

test "masked input renders bullets instead of the typed secret" {
    const alloc = std.testing.allocator;
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(alloc);
    try prompt.syncChoicesFrom(alloc, &.{.{ .question = "API key", .options = &.{.{ .label = "Back" }}, .submission = .input, .masked = true }});
    for ("sk-secret-value") |byte| _ = try prompt.apply(alloc, .{ .insert_ascii = byte });
    for ([_]u16{ 60, 12 }) |width| {
        const text = try composeQuestionPanelText(alloc, prompt.projection().?, width, .en, .{});
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "secret") == null);
        try std.testing.expect(std.mem.find(u8, text, "sk-") == null);
        try std.testing.expectEqual(@as(usize, "sk-secret-value".len), std.mem.count(u8, text, "•"));
        try expectQuestionPanelRowsMatch(&prompt, width);
    }
}

test "long predefined answer labels wrap into measured continuation rows" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "Run the complete verification suite before pushing", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which action should I take?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 32;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, .en, .{});
    defer std.testing.allocator.free(text);

    // The ordinal and label are separate styled runs but share the first row.
    try expectVisibleIndentBefore(text, "1. ", 4);
    try expectVisibleIndentBefore(text, "Run the complete", 7);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "❯"));
    try expectVisibleIndentBefore(text, "verification suite", 7);
    try expectVisibleIndentBefore(text, "before pushing", 7);
    try std.testing.expect(std.mem.find(u8, text, "…") == null);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
    }

    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "long answer descriptions wrap in their measured column" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{
            .label = "Thorough",
            .description = "Run the complete verification suite before pushing this branch",
        },
        .{ .label = "Skip", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which action should I take?", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 60;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, .en, .{});
    defer std.testing.allocator.free(text);
    const description_indent = questionDescriptionColumn(width) - 1;

    try expectVisibleIndentBefore(text, "Run the complete verification", description_indent);
    try expectVisibleIndentBefore(text, "suite before pushing this", description_indent);
    try expectVisibleIndentBefore(text, "branch", description_indent);
    try std.testing.expect(std.mem.find(u8, text, "Run the complete verification…") == null);
    try expectQuestionPanelRowsMatch(&prompt, width);
}

test "question labels that cannot break between words stack their descriptions" {
    var prompt = question_prompt.QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const options = [_]types.QuestionOption{
        .{ .label = "openai-chat-completions", .description = "OpenAI Chat Completions compatible" },
        .{ .label = "anthropic", .description = "Anthropic Messages" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Add provider  Protocol\nChoose the wire protocol.", .options = &options },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    const width: u16 = 60;
    const text = try composeQuestionPanelText(std.testing.allocator, prompt.projection().?, width, .en, .{});
    defer std.testing.allocator.free(text);

    // The identifier stays whole and every description moves under its label.
    try std.testing.expect(std.mem.find(u8, text, "openai-chat-completions") != null);
    try expectVisibleIndentBefore(text, "OpenAI Chat Completions compatible", 7);
    try expectVisibleIndentBefore(text, "Anthropic Messages", 7);
    // Only the question's first line is primary; its explanation is secondary.
    const explanation = std.mem.find(u8, text, "Choose the wire protocol.") orelse return error.TestExpectedEqual;
    const secondary = shared_theme.roleStyle(.secondary);
    try std.testing.expect(explanation >= secondary.len and
        std.mem.eql(u8, text[explanation - secondary.len .. explanation], secondary));
    // The panel ends on its last option row; the footer gap row follows it.
    try std.testing.expect(!std.mem.endsWith(u8, text, "\n\n"));
    try expectQuestionPanelRowsMatch(&prompt, width);
}

fn expectVisibleIndentBefore(text: []const u8, needle: []const u8, expected: usize) !void {
    const needle_start = std.mem.find(u8, text, needle) orelse return error.TestExpectedEqual;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..needle_start], '\n')) |newline|
        newline + 1
    else
        0;
    try std.testing.expectEqual(
        expected,
        display_width.visibleWidthIgnoringAnsi(text[line_start..needle_start]),
    );
}

test "freeform answers wrap into measured continuation rows" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        yes_description: ?[]const u8 = null,
        typed: []const u8 = "",
        pasted: []const u8 = "",
        present: []const []const u8,
        rows: u16,
    }{
        .{
            .yes_description = "go ahead",
            .typed = "abcdefghijklmnopqrstuvwxyz0123456789",
            .present = &.{ "abcdefghijklmnopq", "rstuvwxyz01234567", "89" },
            .rows = 8,
        },
        // Exactly the freeform content width at 24 cols (24 - 7 prefix), so the
        // cursor lands on a synthetic continuation row.
        .{ .typed = "abcdefghijklmnopq", .present = &.{"\n       \x1b[7m "}, .rows = 6 },
        .{ .pasted = "first line\nsecond line", .present = &.{ "first line", "second line" }, .rows = 6 },
    };
    for (cases) |case| {
        var prompt = question_prompt.QuestionPrompt{};
        defer prompt.deinit(alloc);
        const options = [_]types.QuestionOption{
            .{ .label = "Yes", .description = case.yes_description },
            .{ .label = "No", .description = null },
        };
        const entries = [_]types.QuestionBatchEntry{
            .{ .question = "Should we proceed?", .options = &options },
        };
        try prompt.syncFrom(alloc, &entries);
        prompt.moveChoice(.previous);
        for (case.typed) |byte| _ = try prompt.apply(alloc, .{ .insert_ascii = byte });
        if (case.pasted.len > 0) {
            try std.testing.expectEqual(
                question_prompt.FreeformInsertResult.inserted,
                try prompt.insertFreeformSlice(alloc, case.pasted, 128),
            );
        }

        const width: u16 = 24;
        const text = try composeQuestionPanelText(alloc, prompt.projection().?, width, .en, .{});
        defer alloc.free(text);
        for (case.present) |needle| try std.testing.expect(std.mem.find(u8, text, needle) != null);
        try std.testing.expect(std.mem.find(u8, text, "…") == null);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= width);
        }
        try std.testing.expectEqual(case.rows, questionPanelRowCount(prompt.projection().?, width, .en));
        try expectQuestionPanelRowsMatch(&prompt, width);
    }
}
