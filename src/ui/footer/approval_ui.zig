const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const diff_mod = @import("../../core/output/diff.zig");
const approval_decision = @import("../../core/permissions/approval_decision.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const permission_request = @import("../../core/permissions/permission_request.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const transcript_runtime = @import("../transcript/runtime.zig");
const approval_readiness = @import("approval_readiness.zig");
const interaction_state = @import("interaction_state.zig");
const paper = @import("paper.zig");
const list_window = @import("../../core/shared/list_window.zig");
const row_text = @import("row_text.zig");
const selection_motion = @import("selection_motion.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const messages = i18n.ui_approval;

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalProjection = approval_prompt.Projection;

pub const FileApprovalScreenRowKind = union(enum) {
    divider,
    /// Title row; the review screen paints it above the diff.
    header,
    /// File path alone; the review screen paints it above the diff.
    path,
    /// File path and question; it identifies the file next to the choices.
    question,
    choice: u8,
    hint,
};

const ComposedFileApprovalScreenRow = struct {
    text: std.ArrayList(u8),
    complete: bool,
};

/// Reuses the footer's file-approval chrome in the alternate review screen.
/// `blocked_hint` is the localized suffix shown beside the selected affirmative
/// choice while it is blocked.
/// The caller owns `text`.
pub fn composeFileApprovalScreenRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    origin: permission_request.RequestOrigin,
    selected_choice: u8,
    width: u16,
    kind: FileApprovalScreenRowKind,
    affirmative_visible: bool,
    blocked_hint: []const u8,
    document_scrollable: bool,
    amendment: ?ApprovalProjection,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !ComposedFileApprovalScreenRow {
    return switch (kind) {
        .divider => .{
            .text = try (paper.QuietRule{ .width = width }).compose(alloc),
            .complete = true,
        },
        .header => {
            const header = projectFileApprovalHeader(request, width, locale);
            return .{
                .text = try composeFileApprovalHeaderRow(
                    alloc,
                    request,
                    header,
                    origin,
                    if (amendment) |value| value.request else null,
                    width,
                    locale,
                ),
                .complete = header.action_visible,
            };
        },
        .path => .{
            .text = try composeFileApprovalPathRow(
                alloc,
                request,
                projectFileApprovalHeader(request, width, locale),
            ),
            .complete = projectFileApprovalHeader(request, width, locale).path.complete_basename_visible,
        },
        .question => .{
            .text = try composeFileApprovalQuestionRow(
                alloc,
                request,
                projectFileApprovalHeader(request, width, locale),
                width,
                locale,
            ),
            .complete = projectFileApprovalHeader(request, width, locale).path.complete_basename_visible,
        },
        .choice => |index| .{
            .text = try composeFileApprovalChoiceRow(
                alloc,
                request,
                selected_choice,
                index,
                amendment,
                width,
                if (index < 2 and !affirmative_visible) blocked_hint else null,
                locale,
                tint,
            ),
            .complete = fileApprovalChoiceLabelFits(request, index, width, locale),
        },
        .hint => .{
            .text = try composeFileApprovalHintRow(alloc, amendment, document_scrollable, width, locale),
            .complete = true,
        },
    };
}

/// Rows of the inline approval panel for `request` in `locale`.
pub fn inlineApprovalPanelRows(
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    width: u16,
    locale: i18n.Locale,
) !u16 {
    var panel = try ApprovalPanel.init(alloc, request, width, locale);
    defer panel.deinit(alloc);
    return panel.rowCount();
}

/// Rows the inline panel needs in its widest-wrapping locale. Screen routing
/// runs without a locale, so it decides conservatively; the command rows do
/// not depend on locale and are measured once. Routing asks on every frame
/// while a request is open, so the answer is cached by the request's
/// rendered content and the width.
pub fn approvalPanelRowsAnyLocale(
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    width: u16,
) !u16 {
    const key = panelContentKey(request, width);
    if (any_locale_rows_cache.key == key) return any_locale_rows_cache.rows;
    var chrome_rows: u16 = 0;
    for (std.enums.values(i18n.Locale)) |locale| {
        var panel = try ApprovalPanel.build(alloc, request, width, locale, false);
        defer panel.deinit(alloc);
        chrome_rows = @max(chrome_rows, panel.rowCount());
    }
    var rows = chrome_rows;
    if (commandTargetForApproval(request.label, request.command)) |target| {
        var encoded = try projectCommandText(alloc, target);
        defer encoded.deinit(alloc);
        rows +|= try commandRowCount(encoded.bytes, inlineCommandContentWidth(width));
    }
    any_locale_rows_cache = .{ .key = key, .rows = rows };
    return rows;
}

threadlocal var any_locale_rows_cache: struct { key: u64 = 0, rows: u16 = 0 } = .{};

/// Hash of every request field the panel renders, plus the width.
fn panelContentKey(request: permission_request.PermissionRequest, width: u16) u64 {
    var hasher = std.hash.Wyhash.init(0x5eed_a990);
    hasher.update(std.mem.asBytes(&width));
    hasher.update(std.mem.asBytes(&request.root_turn_id));
    hasher.update(std.mem.asBytes(&request.id));
    hasher.update(&.{ @intFromBool(request.confirmation_only), @intFromBool(request.desktop != null), @intFromBool(request.tool_arguments_preview != null) });
    for ([_]?[]const u8{
        request.label,
        request.command,
        request.explanation,
        request.tool_arguments_preview,
        request.root_request,
        if (request.desktop) |desktop| desktop.grant_target else null,
        switch (request.origin) {
            .active_session => null,
            .subagent => |name| name,
        },
    }) |field| {
        const bytes = field orelse "";
        hasher.update(std.mem.asBytes(&bytes.len));
        hasher.update(bytes);
    }
    const value = hasher.final();
    return if (value == 0) 1 else value;
}

pub fn commandRowCount(encoded: []const u8, content_width: usize) !u16 {
    var rows = CommandRowIterator.init(encoded, content_width);
    var count: u16 = 0;
    while (try rows.next()) |_| count +|= 1;
    return count;
}

const PanelPart = enum { header, question, reason, explanation, action, arguments, command, gap, choice };

const PanelRow = struct {
    part: PanelPart,
    first: bool = true,
    /// Byte range into the panel's field texts, or into the encoded command
    /// for `.command` rows.
    start: usize = 0,
    end: usize = 0,
    choice: u8 = 0,
    command_role: @FieldType(CommandRow, "role") = .command,
    /// Last row of a capped field; it ends with `…`.
    truncated: bool = false,
};

/// Tool argument previews are untrusted, already bounded projections; they
/// wrap to at most this many rows so a large payload cannot push the choices
/// out of the footer.
const max_argument_rows: usize = 3;
const choice_text_indent = paper.sheet_inset + paper.SelectionRow.caret_cells + 3;

/// One approval's rows, shared by the inline footer and the command review
/// screen. Every field wraps between words, so attribution, the question, the
/// reason, the exact action and every choice stay whole at any width. Only
/// the kind chip is optional metadata: it is shown beside a one-row title or
/// dropped whole. Row structure depends on the request alone, never on the
/// selection or an open amendment, so the footer height stays stable.
pub const ApprovalPanel = struct {
    width: u16,
    locale: i18n.Locale,
    texts: std.ArrayList(u8) = .empty,
    command: ?ProjectedCommandText = null,
    rows: std.ArrayList(PanelRow) = .empty,
    kind: []const u8 = "",
    kind_visible: bool = false,
    title_width: usize = 0,
    reason_label_width: usize = 0,
    arguments_label: bool = false,
    choice_count: u8 = 3,

    pub fn init(
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        width: u16,
        locale: i18n.Locale,
    ) !ApprovalPanel {
        return build(alloc, request, width, locale, true);
    }

    /// `with_command` false leaves the command target out, for the review
    /// screen that scrolls the command itself and for locale-free measuring.
    pub fn build(
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        width: u16,
        locale: i18n.Locale,
        with_command: bool,
    ) !ApprovalPanel {
        var panel: ApprovalPanel = .{ .width = width, .locale = locale };
        errdefer panel.deinit(alloc);
        try panel.layout(alloc, request, with_command);
        return panel;
    }

    pub fn deinit(self: *ApprovalPanel, alloc: Allocator) void {
        self.rows.deinit(alloc);
        self.texts.deinit(alloc);
        if (self.command) |*encoded| encoded.deinit(alloc);
    }

    pub fn rowCount(self: *const ApprovalPanel) u16 {
        return @intCast(@min(self.rows.items.len, std.math.maxInt(u16)));
    }

    /// Rows that open the panel before its action: title, question, reason.
    pub fn leadRowCount(self: *const ApprovalPanel) u16 {
        var count: u16 = 0;
        for (self.rows.items) |row| switch (row.part) {
            .header, .question, .reason, .explanation => count += 1,
            else => break,
        };
        return count;
    }

    pub fn choiceRowStart(self: *const ApprovalPanel) u16 {
        for (self.rows.items, 0..) |row, index| {
            if (row.part == .choice) return @intCast(index);
        }
        return self.rowCount();
    }

    pub fn choiceRowCount(self: *const ApprovalPanel) u16 {
        return self.rowCount() - self.choiceRowStart();
    }

    /// Attribution rows: the title, including a background turn's owner.
    pub fn headerRowCount(self: *const ApprovalPanel) u16 {
        var count: u16 = 0;
        for (self.rows.items) |row| {
            if (row.part != .header) break;
            count += 1;
        }
        return count;
    }

    /// Panel indices of the exact action and its arguments, for a review
    /// that scrolls them; empty when the request carries a command.
    pub fn actionRows(self: *const ApprovalPanel) struct { start: u16, count: u16 } {
        const start = self.leadRowCount();
        var count: u16 = 0;
        for (self.rows.items[start..]) |row| switch (row.part) {
            .action, .arguments => count += 1,
            else => break,
        };
        return .{ .start = start, .count = count };
    }

    fn layout(
        self: *ApprovalPanel,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        with_command: bool,
    ) !void {
        var label = try text_utils.encodeTerminalSafe(alloc, request.label, diff_mod.max_request_projection_bytes);
        defer label.deinit(alloc);
        const surface = approvalSurface(request);
        const target = approvalTarget(label.bytes);
        const width: usize = self.width;
        const body_width = @max(width -| 2, 1);

        var title = try approvalTitle(alloc, request.origin, request, messages.text(self.locale, .title), self.locale);
        defer title.deinit(alloc);
        self.kind = approvalKind(label.bytes, surface, self.locale);
        self.title_width = display_width.visibleWidth(title.text);
        const title_range = try self.appendText(alloc, title.text);
        self.kind_visible = self.title_width + 2 + display_width.visibleWidth(self.kind) <= width -| 4;
        try self.appendWrapped(alloc, .header, title_range, body_width, body_width, 0);

        const question = try self.appendText(alloc, approvalQuestion(label.bytes, surface, self.locale));
        try self.appendWrapped(alloc, .question, question, body_width, body_width, 0);

        if (request.explanation) |explanation| {
            const range = try self.appendText(alloc, explanation);
            const explanation_width = @max(body_width -| paper.InlineCallout.glyph_cells, 1);
            try self.appendWrapped(alloc, .explanation, range, explanation_width, explanation_width, 0);
        } else {
            var reason_buf: [512]u8 = undefined;
            const reason = try approvalReason(&reason_buf, label.bytes, target, surface, self.locale);
            if (reason.len > 0) {
                self.reason_label_width = display_width.visibleWidth(messages.text(self.locale, .reason_label));
                const range = try self.appendText(alloc, reason);
                const reason_width = @max(body_width -| (self.reason_label_width + paper.InlineCallout.glyph_cells), 1);
                try self.appendWrapped(alloc, .reason, range, reason_width, reason_width, 0);
            }
        }

        if (commandTargetForApproval(request.label, request.command)) |command| {
            if (with_command) {
                self.command = try projectCommandText(alloc, command);
                const bytes = self.command.?.bytes;
                var rows = CommandRowIterator.init(bytes, inlineCommandContentWidth(self.width));
                while (try rows.next()) |row| {
                    const start = if (row.text.len == 0) 0 else @intFromPtr(row.text.ptr) - @intFromPtr(bytes.ptr);
                    try self.rows.append(alloc, .{ .part = .command, .start = start, .end = start + row.text.len, .command_role = row.role });
                }
            }
        } else {
            // Desktop labels end with an untrusted window title; show it whole
            // instead of treating title text as a risk/network annotation.
            const action = if (request.desktop != null) label.bytes else approvalActionTarget(target);
            const range = try self.appendText(alloc, action);
            try self.appendWrapped(alloc, .action, range, body_width, body_width, 0);
            if (request.tool_arguments_preview) |raw_preview| {
                var preview = try text_utils.encodeTerminalSafe(alloc, raw_preview, permission_request.max_tool_arguments_preview_bytes);
                defer preview.deinit(alloc);
                const nested_width = @max(width -| 4, 1);
                const label_width = display_width.visibleWidth(messages.text(self.locale, .tool_arguments));
                // The label is optional context; it drops whole when it would
                // leave the arguments too little room.
                self.arguments_label = label_width + 16 <= nested_width;
                const range_preview = try self.appendText(alloc, preview.bytes);
                const first_width = if (self.arguments_label) nested_width - label_width else nested_width;
                try self.appendWrapped(alloc, .arguments, range_preview, first_width, nested_width, max_argument_rows);
            }
        }

        try self.rows.append(alloc, .{ .part = .gap });

        self.choice_count = if (request.confirmation_only) 2 else 3;
        var choice: u8 = 0;
        while (choice < self.choice_count) : (choice += 1) {
            var scratch: [row_text.max_top_row_len]u8 = undefined;
            const choice_label = try approvalChoiceLabel(&scratch, request, choice, self.locale);
            const range = try self.appendText(alloc, choiceText(choice_label));
            const first_row = self.rows.items.len;
            const choice_width = @max(width -| choice_text_indent, 1);
            try self.appendWrapped(alloc, .choice, range, choice_width, choice_width, 0);
            for (self.rows.items[first_row..]) |*row| row.choice = choice;
        }
    }

    const Range = struct { start: usize, end: usize };

    fn appendText(self: *ApprovalPanel, alloc: Allocator, text: []const u8) !Range {
        const start = self.texts.items.len;
        try self.texts.appendSlice(alloc, text);
        return .{ .start = start, .end = self.texts.items.len };
    }

    /// Appends a field's rows; `max_rows` zero means unbounded.
    fn appendWrapped(
        self: *ApprovalPanel,
        alloc: Allocator,
        part: PanelPart,
        range: Range,
        first_width: usize,
        continuation_width: usize,
        max_rows: usize,
    ) !void {
        const text = self.texts.items[range.start..range.end];
        var start: usize = 0;
        var count: usize = 0;
        while (true) : (count += 1) {
            const cells = if (count == 0) first_width else continuation_width;
            const cut = nextFieldRow(text, start, cells);
            const capped = max_rows > 0 and count + 1 == max_rows and cut.next < text.len;
            try self.rows.append(alloc, .{
                .part = part,
                .first = count == 0,
                .start = range.start + start,
                .end = range.start + if (capped) text.len else cut.end,
                .truncated = capped,
            });
            if (capped or cut.next >= text.len) break;
            start = cut.next;
        }
    }

    /// Caller owns the returned row.
    pub fn compose(
        self: *const ApprovalPanel,
        alloc: Allocator,
        approval: ApprovalProjection,
        row_index: u16,
        tint: selection_motion.Tint,
    ) !std.ArrayList(u8) {
        if (row_index >= self.rows.items.len) return .empty;
        const row = self.rows.items[row_index];
        if (row.part == .choice and approval.amendmentChoice() == row.choice) {
            if (row.first) return composeApprovalAmendmentPanelRow(alloc, approval, row.choice, self.width, self.locale, tint);
            return .empty;
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var builder: paper.RowBuilder = .init(&out.writer, self.width);
        const text = if (row.part == .command) self.command.?.bytes[row.start..row.end] else self.texts.items[row.start..row.end];
        switch (row.part) {
            .header => {
                try builder.inset(paper.sheet_inset);
                if (row.first and self.kind_visible) builder.right_margin = paper.sheet_inset;
                try (paper.FolioHeader{
                    .title = text,
                    .title_role = .secondary,
                    .meta = if (row.first and self.kind_visible) self.kind else null,
                }).write(&builder);
            },
            .question, .action => {
                try builder.inset(paper.sheet_inset);
                try builder.appendRole(.primary, text);
            },
            .reason => {
                if (row.first) {
                    try (paper.InlineCallout{ .tone = .info, .text = messages.text(self.locale, .reason_label) }).write(&builder);
                } else try builder.inset(paper.sheet_inset + paper.InlineCallout.glyph_cells + self.reason_label_width);
                try builder.appendRole(.secondary, text);
            },
            .explanation => if (row.first) {
                try (paper.InlineCallout{ .text = text }).write(&builder);
            } else {
                try builder.inset(paper.sheet_inset + paper.InlineCallout.glyph_cells);
                try builder.appendRole(.muted, text);
            },
            .arguments => {
                try builder.inset(4);
                if (row.first and self.arguments_label) try builder.appendRole(.muted, messages.text(self.locale, .tool_arguments));
                if (row.truncated and builder.remaining() > 0) {
                    try builder.appendRole(.secondary, text_utils.prefixTerminalSafeByWidth(text, builder.remaining() - 1));
                    try builder.appendRole(.muted, "…");
                } else try builder.appendRole(.secondary, text);
            },
            .command => try writeProjectedCommandRow(&builder, .{ .text = text, .role = row.command_role }),
            .gap => {},
            .choice => {
                const number = [3]u8{ '1' + row.choice, '.', ' ' };
                const selection: paper.SelectionRow = .{ .selected = approval.choice_index == row.choice, .prefix = &number, .tint = tint, .row_index = row.choice };
                if (row.first) {
                    try builder.inset(paper.sheet_inset);
                    try selection.writeLead(&builder);
                } else try builder.inset(choice_text_indent);
                var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
                try builder.appendRawStyle(selection.labelStyle(&style_buf), text);
            },
        }
        return out.toArrayList();
    }
};

/// Choice labels carry their ASCII `N. ` ordinal; the panel paints the
/// ordinal itself so wrapped label rows can hang under the label text.
fn choiceText(label: []const u8) []const u8 {
    if (label.len >= 3 and std.ascii.isDigit(label[0]) and std.mem.eql(u8, label[1..3], ". ")) return label[3..];
    return label;
}

const FieldCut = struct { end: usize, next: usize };

/// One wrapped row of a field: breaks between words (and around East Asian
/// characters) through the shared line breaker, falling back to one whole
/// display unit when nothing fits.
fn nextFieldRow(text: []const u8, start: usize, cells: usize) FieldCut {
    if (start >= text.len) return .{ .end = text.len, .next = text.len };
    const fit = line_break.fit(text[start..], @max(cells, 1));
    if (fit.end == 0 and fit.next == 0) {
        const unit = display_width.displayUnitAt(text, start);
        return .{ .end = start + unit.byte_len, .next = start + unit.byte_len };
    }
    return .{ .end = start + fit.end, .next = start + fit.next };
}

/// Terminal-safe command text for approval surfaces. LF is retained as a
/// structural row boundary; every other control and invalid byte follows the
/// shared terminal-safe encoding policy.
pub const ProjectedCommandText = struct {
    bytes: []u8,

    pub fn deinit(self: *ProjectedCommandText, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
    }
};

pub fn projectCommandText(
    alloc: Allocator,
    command: []const u8,
) !ProjectedCommandText {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var encoder = text_utils.IncrementalTerminalSafeEncoder{};
    var line_start: usize = 0;
    for (command, 0..) |byte, index| {
        if (byte != '\n') continue;
        try encoder.append(&out.writer, command[line_start..index]);
        try encoder.finish(&out.writer);
        try out.writer.writeByte('\n');
        line_start = index + 1;
    }
    try encoder.append(&out.writer, command[line_start..]);
    try encoder.finish(&out.writer);

    return .{ .bytes = try out.toOwnedSlice() };
}

/// Walks the wrapped segments of an encoded command at the panel's content
/// width. Measurement and painting share this segmentation so the row count
/// cannot drift from the painted rows. Both inline and alternate review
/// prefer word boundaries and retain terminal-safe hard-cut fallback.
const CommandSegmentIterator = struct {
    remaining: []const u8,
    content_width: usize,
    trailing_empty_line: bool = false,

    pub fn initContentWidth(
        encoded: []const u8,
        content_width: usize,
    ) CommandSegmentIterator {
        return .{
            .remaining = encoded,
            .content_width = content_width,
        };
    }

    pub fn next(self: *CommandSegmentIterator) !?[]const u8 {
        if (self.remaining.len == 0) {
            if (!self.trailing_empty_line) return null;
            self.trailing_empty_line = false;
            return "";
        }
        if (self.content_width == 0) return error.CommandDoesNotFit;

        const line_end = std.mem.findScalar(u8, self.remaining, '\n') orelse
            self.remaining.len;
        const line = self.remaining[0..line_end];
        if (line.len == 0) {
            self.consumeHardLine(line_end);
            return "";
        }

        const hard_cut = text_utils.prefixTerminalSafeByWidth(
            line,
            self.content_width,
        );
        if (hard_cut.len == 0) return error.CommandDoesNotFit;

        const segment = if (hard_cut.len < line.len) blk: {
            const soft_cut = display_width.wrapCutIgnoringAnsi(
                line,
                self.content_width,
            );
            break :blk if (soft_cut.len > 0 and soft_cut.len < hard_cut.len)
                soft_cut
            else
                hard_cut;
        } else hard_cut;
        if (segment.len == line.len) {
            self.consumeHardLine(line_end);
        } else {
            const untrimmed = line[segment.len..];
            const trimmed = display_width.trimBreakWhitespace(untrimmed);
            self.remaining = self.remaining[segment.len + untrimmed.len - trimmed.len ..];
        }
        return segment;
    }

    fn consumeHardLine(self: *CommandSegmentIterator, line_end: usize) void {
        if (line_end == self.remaining.len) {
            self.remaining = self.remaining[line_end..];
            return;
        }
        self.remaining = self.remaining[line_end + 1 ..];
        self.trailing_empty_line = self.remaining.len == 0;
    }
};

/// Splits the host's `# shell.run profile=…` environment line from the
/// command the user approves. The command stays prominent; the metadata is
/// painted dim after it.
const CommandParts = struct {
    command: []const u8,
    metadata: []const u8 = "",
};

fn splitCommandMetadata(encoded: []const u8) CommandParts {
    if (!std.mem.startsWith(u8, encoded, "# shell.run ")) return .{ .command = encoded };
    const newline = std.mem.findScalar(u8, encoded, '\n') orelse return .{ .command = encoded };
    return .{ .command = encoded[newline + 1 ..], .metadata = encoded[0..newline] };
}

const CommandRow = struct {
    text: []const u8,
    role: enum { command_first, command, metadata },
};

/// Walks the painted rows of a command review: the wrapped command first,
/// then the dim environment metadata. Measurement and painting share it.
pub const CommandRowIterator = struct {
    command: CommandSegmentIterator,
    metadata: CommandSegmentIterator,
    first: bool = true,

    pub fn init(encoded: []const u8, content_width: usize) CommandRowIterator {
        const parts = splitCommandMetadata(encoded);
        return .{
            .command = CommandSegmentIterator.initContentWidth(parts.command, content_width),
            .metadata = CommandSegmentIterator.initContentWidth(parts.metadata, content_width),
        };
    }

    pub fn next(self: *CommandRowIterator) !?CommandRow {
        if (try self.command.next()) |segment| {
            defer self.first = false;
            return .{ .text = segment, .role = if (self.first) .command_first else .command };
        }
        if (self.first) {
            self.first = false;
            return .{ .text = "", .role = .command_first };
        }
        if (try self.metadata.next()) |segment| return .{ .text = segment, .role = .metadata };
        return null;
    }
};

pub fn writeCommandRow(writer: *std.Io.Writer, row: CommandRow) !void {
    var builder: paper.RowBuilder = .init(writer, std.math.maxInt(usize));
    try writeProjectedCommandRow(&builder, row);
}

fn writeProjectedCommandRow(builder: *paper.RowBuilder, row: CommandRow) !void {
    // The command owns primary contrast, not the bold of the selected choice.
    try builder.inset(paper.sheet_inset);
    try builder.appendRole(if (row.role == .metadata) .muted else .primary, if (row.role == .command_first) "$ " else "  ");
    try builder.appendRole(if (row.role == .metadata) .muted else .primary, row.text);
}

fn inlineCommandContentWidth(width: u16) usize {
    return @max(@as(usize, width) -| display_width.visibleWidth("  $ "), 1);
}

const file_approval_static_rows: usize = 11;
const max_file_approval_projected_rows: usize =
    diff_mod.max_preview_lines + file_approval_static_rows + 1;
const file_approval_left_inset: usize = 2;
const file_approval_right_margin: usize = 2;
const file_approval_choice_prefix_width: usize = 7;
const file_approval_line_number_min_width: usize = 5;

pub const FileApprovalRowKind = union(enum) {
    top_divider,
    header,
    header_preview_spacer,
    preview: usize,
    hidden_preview,
    preview_question_spacer,
    question,
    choice: u8,
    choice_hint_spacer,
    hint,
    bottom_divider,
};

const FileApprovalPathProjection = struct {
    start: usize = 0,
    leading_ellipsis: bool = false,
    complete_basename_visible: bool = false,
};

const FileApprovalHeaderProjection = struct {
    action: []const u8,
    path: FileApprovalPathProjection = .{},
    show_stats: bool = false,
    stats_width: usize = 0,
    action_visible: bool = false,
};

pub const FileApprovalProjection = struct {
    rows: [max_file_approval_projected_rows]FileApprovalRowKind = undefined,
    row_count: usize = 0,
    header: FileApprovalHeaderProjection,
    complete_basename_visible: bool = false,
    all_choice_labels_visible: bool = false,
    changed_or_notice_visible: bool = false,
    hidden_preview_count: usize = 0,
    hidden_preview_disclosed: bool = false,
    preview_number_width: usize = file_approval_line_number_min_width,

    fn append(self: *FileApprovalProjection, row: FileApprovalRowKind) void {
        self.rows[self.row_count] = row;
        self.row_count += 1;
    }

    pub fn slice(self: *const FileApprovalProjection) []const FileApprovalRowKind {
        return self.rows[0..self.row_count];
    }

    pub fn affirmativeEligible(self: FileApprovalProjection) bool {
        return self.complete_basename_visible and
            self.all_choice_labels_visible and
            self.changed_or_notice_visible and
            (self.hidden_preview_count == 0 or
                self.hidden_preview_disclosed);
    }
};

pub fn fileApprovalDesiredRows(preview: diff_mod.FileChangePreview) u16 {
    return @intCast(
        file_approval_static_rows +
            @min(preview.lines.len, diff_mod.max_preview_lines),
    );
}

pub fn fileApprovalPickerRows(
    request: permission_request.FileApprovalRequest,
) u16 {
    return fileApprovalDesiredRows(request.preview) -
        interaction_state.approval_chrome_rows;
}

pub fn projectFileApproval(
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    width: u16,
    allocated_rows: u16,
    locale: i18n.Locale,
) FileApprovalProjection {
    const preview_count = @min(
        request.preview.lines.len,
        diff_mod.max_preview_lines,
    );
    const target_count = @min(
        @as(usize, allocated_rows),
        @as(usize, fileApprovalDesiredRows(request.preview)),
    );
    var result = FileApprovalProjection{
        .header = projectFileApprovalHeader(request, width, locale),
    };
    if (target_count == 0) return result;

    var remaining = target_count;
    var choice_selected = [_]bool{false} ** 3;
    const choice_rows = @min(@as(usize, 3), remaining);
    const choice_window = list_window.centered(
        3,
        @min(@as(usize, selected_choice), 2),
        @intCast(choice_rows),
    );
    for (choice_window.start..choice_window.end) |index| {
        choice_selected[index] = true;
    }
    remaining -= choice_rows;

    const header_selected = remaining > 0;
    if (header_selected) remaining -= 1;
    const question_selected = remaining > 0;
    if (question_selected) remaining -= 1;

    var preview_selected =
        [_]bool{false} ** diff_mod.max_preview_lines;
    var selected_preview_count: usize = 0;
    if (remaining > 0) {
        for (request.preview.lines[0..preview_count], 0..) |line, index| {
            if (!fileApprovalPreviewLineQualifies(line)) continue;
            preview_selected[index] = true;
            selected_preview_count = 1;
            remaining -= 1;
            break;
        }
    }

    var disclosure_selected = false;
    const unselected_preview_count = preview_count - selected_preview_count;
    if (unselected_preview_count <= remaining) {
        for (0..preview_count) |index| {
            if (preview_selected[index]) continue;
            preview_selected[index] = true;
            selected_preview_count += 1;
            remaining -= 1;
        }
    } else if (remaining > 0) {
        disclosure_selected = true;
        remaining -= 1;
        for (0..preview_count) |index| {
            if (remaining == 0) break;
            if (preview_selected[index]) continue;
            preview_selected[index] = true;
            selected_preview_count += 1;
            remaining -= 1;
        }
    }

    const top_divider_selected = remaining > 0;
    if (top_divider_selected) remaining -= 1;
    const bottom_divider_selected = remaining > 0;
    if (bottom_divider_selected) remaining -= 1;
    const hint_selected = remaining > 0;
    if (hint_selected) remaining -= 1;
    const header_preview_spacer_selected = remaining > 0;
    if (header_preview_spacer_selected) remaining -= 1;
    const preview_question_spacer_selected = remaining > 0;
    if (preview_question_spacer_selected) remaining -= 1;
    const choice_hint_spacer_selected = remaining > 0;

    if (top_divider_selected) result.append(.top_divider);
    if (header_selected) result.append(.header);
    if (header_preview_spacer_selected) {
        result.append(.header_preview_spacer);
    }
    for (0..preview_count) |index| {
        if (!preview_selected[index]) continue;
        result.append(.{ .preview = index });
        if (fileApprovalPreviewLineQualifies(request.preview.lines[index])) {
            result.changed_or_notice_visible = true;
        }
        result.preview_number_width = @max(
            result.preview_number_width,
            previewLineNumberWidth(request.preview.lines[index]),
        );
    }
    if (disclosure_selected) result.append(.hidden_preview);
    if (preview_question_spacer_selected) {
        result.append(.preview_question_spacer);
    }
    if (question_selected) result.append(.question);
    for (choice_selected, 0..) |selected, index| {
        if (selected) result.append(.{ .choice = @intCast(index) });
    }
    if (choice_hint_spacer_selected) {
        result.append(.choice_hint_spacer);
    }
    if (hint_selected) result.append(.hint);
    if (bottom_divider_selected) result.append(.bottom_divider);

    result.hidden_preview_count = preview_count - selected_preview_count;
    result.hidden_preview_disclosed = disclosure_selected;
    result.complete_basename_visible =
        header_selected and
        result.header.action_visible and
        result.header.path.complete_basename_visible;
    result.all_choice_labels_visible =
        choice_rows == 3 and
        fileApprovalChoiceLabelFits(request, 0, width, locale) and
        fileApprovalChoiceLabelFits(request, 1, width, locale) and
        fileApprovalChoiceLabelFits(request, 2, width, locale);
    return result;
}

pub fn fileApprovalAffirmativeReady(
    shell: anytype,
    approval: ApprovalProjection,
) bool {
    const settled = approval_readiness.settledFileApproval(shell, approval) orelse return false;
    const allocated_rows = approval_readiness.committedFooterApprovalRows(shell) orelse return false;
    return projectFileApproval(
        settled.file_request,
        approval.choice_index,
        settled.cols,
        allocated_rows,
        shell.locale,
    ).affirmativeEligible();
}

fn fileApprovalPreviewLineQualifies(line: diff_mod.PreviewLine) bool {
    return switch (line.op) {
        .addition, .deletion, .notice => true,
        .context, .elision => false,
    };
}

fn previewLineNumberWidth(line: diff_mod.PreviewLine) usize {
    const number = line.new_line orelse line.old_line orelse return 0;
    return decimalDigits(number);
}

fn decimalDigits(value: usize) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) {
        remaining /= 10;
    }
    return digits;
}

fn fileApprovalAction(
    request: permission_request.FileApprovalRequest,
    locale: i18n.Locale,
) []const u8 {
    if (request.intent == .equality_disclosure) return messages.text(locale, .file_action_check);
    return switch (request.kind) {
        .write => messages.text(locale, .file_action_write),
        .edit => messages.text(locale, .file_action_edit),
    };
}

fn fileApprovalQuestion(
    request: permission_request.FileApprovalRequest,
    locale: i18n.Locale,
) []const u8 {
    return if (request.intent == .equality_disclosure)
        messages.text(locale, .file_question_reveal)
    else
        messages.text(locale, .file_question_apply);
}

fn projectFileApprovalHeader(
    request: permission_request.FileApprovalRequest,
    width: u16,
    locale: i18n.Locale,
) FileApprovalHeaderProjection {
    const action = fileApprovalAction(request, locale);
    const action_width = display_width.visibleWidth(action);
    const outer_width: usize = width;
    const inner_width = outer_width -|
        (file_approval_left_inset + file_approval_right_margin);
    var result = FileApprovalHeaderProjection{
        .action = action,
        .action_visible = action_width <= inner_width,
    };
    if (!result.action_visible or inner_width <= action_width) return result;

    const stats_visible =
        request.preview.additions > 0 or request.preview.deletions > 0;
    const stats_width = if (stats_visible)
        4 +
            decimalDigits(request.preview.additions) +
            decimalDigits(request.preview.deletions)
    else
        0;
    if (stats_visible) {
        const fixed_width = action_width + 1 + 2 + stats_width;
        if (fixed_width <= inner_width) {
            const path_budget = inner_width - fixed_width;
            const path = projectFileApprovalPath(
                request.preview,
                path_budget,
            );
            if (path.complete_basename_visible) {
                result.path = path;
                result.show_stats = true;
                result.stats_width = stats_width;
                return result;
            }
        }
    }

    result.path = projectFileApprovalPath(
        request.preview,
        inner_width - action_width - 1,
    );
    return result;
}

fn projectFileApprovalPath(
    preview: diff_mod.FileChangePreview,
    width: usize,
) FileApprovalPathProjection {
    if (width == 0) return .{ .start = preview.path.len };
    const full_width = display_width.visibleWidth(preview.path);
    if (full_width <= width) {
        return .{
            .start = 0,
            .complete_basename_visible = true,
        };
    }

    const marker = "…";
    const marker_width = display_width.visibleWidth(marker);
    if (width <= marker_width) {
        return .{ .start = preview.path.len };
    }
    const suffix = text_utils.suffixTerminalSafeByWidth(
        preview.path,
        width - marker_width,
    );
    const start = preview.path.len - suffix.len;
    return .{
        .start = start,
        .leading_ellipsis = true,
        .complete_basename_visible = start <= preview.path_basename_start,
    };
}

fn fileApprovalChoiceLabelFits(
    request: permission_request.FileApprovalRequest,
    choice_index: u8,
    width: u16,
    locale: i18n.Locale,
) bool {
    const outer_width: usize = width;
    if (outer_width < file_approval_choice_prefix_width) return false;
    return fileApprovalChoiceLabelWidth(request, choice_index, locale) <=
        outer_width - file_approval_choice_prefix_width;
}

fn fileApprovalChoiceLabelWidth(
    request: permission_request.FileApprovalRequest,
    choice_index: u8,
    locale: i18n.Locale,
) usize {
    return switch (choice_index) {
        0 => display_width.visibleWidth(messages.text(locale, .file_choice_yes)),
        1 => display_width.visibleWidth(messages.text(locale, .file_choice_always)) - 3 +
            fileApprovalScopeWidth(request.scope, locale),
        2 => display_width.visibleWidth(messages.text(locale, .file_choice_no)),
        else => 0,
    };
}

fn fileApprovalScopeWidth(
    scope: permission_request.FileApprovalScope,
    locale: i18n.Locale,
) usize {
    return switch (scope) {
        .workspace_files => display_width.visibleWidth(messages.text(locale, .file_scope_workspace)),
        .external_tree => |root_tail| display_width.visibleWidth(messages.text(locale, .file_scope_external)) - 3 +
            display_width.visibleWidth(root_tail),
    };
}

pub fn composeFileApprovalRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    projection: *const FileApprovalProjection,
    choice_index: u8,
    amendment: ?ApprovalProjection,
    width: u16,
    kind: FileApprovalRowKind,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    return switch (kind) {
        .top_divider, .bottom_divider => (paper.QuietRule{ .width = width }).compose(alloc),
        .header => composeFileApprovalHeaderRow(
            alloc,
            request,
            projection.header,
            if (amendment) |value| value.request.origin else .active_session,
            if (amendment) |value| value.request else null,
            width,
            locale,
        ),
        .header_preview_spacer,
        .preview_question_spacer,
        .choice_hint_spacer,
        => .empty,
        .preview => |index| composeFileApprovalPreviewRow(
            alloc,
            request.preview,
            request.preview.lines[index],
            projection.preview_number_width,
            width,
            locale,
        ),
        .hidden_preview => composeFileApprovalHiddenPreviewRow(
            alloc,
            projection.hidden_preview_count,
            projection.preview_number_width,
            width,
            locale,
        ),
        .question => composeFileApprovalQuestionRow(
            alloc,
            request,
            projection.header,
            width,
            locale,
        ),
        .choice => |index| composeFileApprovalChoiceRow(
            alloc,
            request,
            choice_index,
            index,
            amendment,
            width,
            if (index < 2 and !projection.affirmativeEligible()) messages.text(locale, .file_resize_to_review) else null,
            locale,
            tint,
        ),
        .hint => composeFileApprovalHintRow(alloc, amendment, false, width, locale),
    };
}

fn composeFileApprovalHeaderRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    projection: FileApprovalHeaderProjection,
    origin: permission_request.RequestOrigin,
    owner: ?permission_request.PermissionRequest,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    row.right_margin = file_approval_right_margin;
    try row.inset(file_approval_left_inset);
    var title = try approvalTitle(alloc, origin, owner, messages.text(locale, .title), locale);
    defer title.deinit(alloc);
    const title_width = display_width.visibleWidth(title.text);
    const action_width = display_width.visibleWidth(projection.action);
    const inner_width = @as(usize, width) -|
        (file_approval_left_inset + file_approval_right_margin);
    const show_stats = projection.show_stats and
        title_width + action_width + projection.stats_width + 3 <= inner_width;
    const right_width = action_width + if (show_stats) 2 + projection.stats_width else 0;
    // Ownership can lengthen the title, but must never hide the action whose
    // visibility is used by the file-approval readiness contract.
    const title_budget = inner_width -| (right_width + 1);

    if (action_width > inner_width) {
        try (paper.FolioHeader{ .title = title.text, .title_role = .secondary }).write(&row);
        return out.toArrayList();
    }
    row.right_margin += row.remaining() -| title_budget;
    try (paper.FolioHeader{ .title = title.text, .title_role = .secondary }).write(&row);
    row.right_margin = file_approval_right_margin;
    try row.padToColumn(row.edge() - right_width);
    try row.appendRole(.secondary, projection.action);
    if (show_stats) {
        var additions_buf: [32]u8 = undefined;
        const additions = std.fmt.bufPrint(&additions_buf, "+{d}", .{request.preview.additions}) catch unreachable;
        var deletions_buf: [32]u8 = undefined;
        const deletions = std.fmt.bufPrint(&deletions_buf, "-{d}", .{request.preview.deletions}) catch unreachable;
        try row.inset(2);
        try (paper.InlineBadge{ .kind = .diff_add, .text = additions }).write(&row);
        try row.inset(2);
        try (paper.InlineBadge{ .kind = .diff_del, .text = deletions }).write(&row);
    }
    return out.toArrayList();
}

fn composeFileApprovalPathRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    projection: FileApprovalHeaderProjection,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (projection.path.start >= request.preview.path.len) return row;
    try appendSpaces(alloc, &row, file_approval_left_inset);
    try row.appendSlice(alloc, shared_theme.roleStyle(.primary));
    if (projection.path.leading_ellipsis) try row.appendSlice(alloc, "…");
    try row.appendSlice(alloc, request.preview.path[projection.path.start..]);
    try row.appendSlice(alloc, paper.reset_style);
    return row;
}

fn composeFileApprovalQuestionRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    projection: FileApprovalHeaderProjection,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    var remaining: usize = width;
    try appendSpacesWithinWidth(
        alloc,
        &row,
        file_approval_left_inset,
        &remaining,
    );
    if (projection.path.start < request.preview.path.len and remaining > 0) {
        try row.appendSlice(alloc, shared_theme.roleStyle(.primary));
        if (projection.path.leading_ellipsis) {
            _ = try appendTerminalSafeClipped(alloc, &row, "…", remaining);
            remaining -|= 1;
        }
        const path = request.preview.path[projection.path.start..];
        _ = try appendTerminalSafeClipped(alloc, &row, path, remaining);
        remaining -|= display_width.visibleWidth(path);
        try row.appendSlice(alloc, paper.reset_style);
    }
    if (remaining > 0) {
        const separator = "  ";
        _ = try appendTerminalSafeClipped(alloc, &row, separator, remaining);
        remaining -|= display_width.visibleWidth(separator);
    }
    _ = try appendTerminalSafeClipped(
        alloc,
        &row,
        fileApprovalQuestion(request, locale),
        remaining,
    );
    try row.appendSlice(alloc, paper.reset_style);
    return row;
}

fn composeFileApprovalPreviewRow(
    alloc: Allocator,
    preview: diff_mod.FileChangePreview,
    line: diff_mod.PreviewLine,
    number_width: usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    var remaining: usize = width;
    try appendSpacesWithinWidth(
        alloc,
        &row,
        file_approval_left_inset,
        &remaining,
    );

    if (line.op == .elision or line.op == .notice) {
        var notice_buf: [256]u8 = undefined;
        const notice = try diff_mod.previewLineText(&notice_buf, preview, line, locale);
        try appendSpacesWithinWidth(
            alloc,
            &row,
            number_width + 2,
            &remaining,
        );
        try row.appendSlice(alloc, shared_theme.roleStyle(.muted));
        _ = try appendTerminalSafeClipped(
            alloc,
            &row,
            notice,
            remaining,
        );
        try row.appendSlice(alloc, paper.reset_style);
        return row;
    }

    const number = line.new_line orelse line.old_line orelse 0;
    var number_buf: [32]u8 = undefined;
    const number_text = std.fmt.bufPrint(
        &number_buf,
        "{d}",
        .{number},
    ) catch unreachable;
    try appendSpacesWithinWidth(
        alloc,
        &row,
        number_width -| display_width.visibleWidth(number_text),
        &remaining,
    );
    try row.appendSlice(alloc, shared_theme.roleStyle(.muted));
    _ = try appendTerminalSafeClipped(
        alloc,
        &row,
        number_text,
        remaining,
    );
    try row.appendSlice(alloc, paper.reset_style);
    remaining -|= display_width.visibleWidth(number_text);
    try appendSpacesWithinWidth(alloc, &row, 1, &remaining);

    const op: []const u8 = switch (line.op) {
        .addition => "+",
        .deletion => "-",
        .context => " ",
        .elision, .notice => unreachable,
    };
    const style = switch (line.op) {
        .addition => shared_theme.current().diff_added_style,
        .deletion => shared_theme.current().diff_removed_style,
        .context => shared_theme.roleStyle(.muted),
        .elision, .notice => unreachable,
    };
    try row.appendSlice(alloc, style);
    _ = try appendTerminalSafeClipped(alloc, &row, op, remaining);
    remaining -|= display_width.visibleWidth(op);
    try appendSpacesWithinWidth(alloc, &row, 1, &remaining);
    _ = try appendTerminalSafeClipped(
        alloc,
        &row,
        line.text,
        remaining,
    );
    try row.appendSlice(alloc, paper.reset_style);
    return row;
}

fn composeFileApprovalHiddenPreviewRow(
    alloc: Allocator,
    hidden_count: usize,
    number_width: usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var text_buf: [256]u8 = undefined;
    const text = try if (hidden_count == 1)
        formatMessage(&text_buf, locale, .file_hidden_preview_one, .{hidden_count})
    else
        formatMessage(&text_buf, locale, .file_hidden_preview_many, .{hidden_count});
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    var remaining: usize = width;
    try appendSpacesWithinWidth(
        alloc,
        &row,
        file_approval_left_inset + number_width + 2,
        &remaining,
    );
    try row.appendSlice(alloc, shared_theme.roleStyle(.muted));
    _ = try appendTerminalSafeClipped(
        alloc,
        &row,
        text,
        remaining,
    );
    try row.appendSlice(alloc, paper.reset_style);
    return row;
}

fn composeFileApprovalChoiceRow(
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    selected_index: u8,
    row_index: u8,
    amendment: ?ApprovalProjection,
    width: u16,
    blocked_hint: ?[]const u8,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const selected = row_index == selected_index;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(file_approval_left_inset);
    const number = [3]u8{ '1' + row_index, '.', ' ' };
    const selection: paper.SelectionRow = .{
        .selected = selected,
        .tint = tint,
        .row_index = row_index,
        .label_role = if (blocked_hint != null) .muted else .secondary,
        .selected_style = if (blocked_hint != null) shared_theme.roleStyle(.muted) else null,
    };
    try selection.writeLead(&row);
    if (blocked_hint != null) try row.appendRole(.warning, "! ");
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const style = selection.labelStyle(&style_buf);
    try row.appendRawStyle(style, &number);

    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(alloc);
    try appendFileApprovalChoiceLabel(alloc, &label, request, row_index, amendment, row.remaining(), locale);
    const amended = if (amendment) |approval| approval.amendmentChoice() == row_index else false;
    if (amended and display_width.visibleWidthIgnoringAnsi(label.items) <= row.remaining()) {
        try row.appendAnsi(style, label.items);
    } else if (!amended) {
        const clipped = display_width.visibleWidth(label.items) > row.remaining();
        if (clipped and row.remaining() > 0) {
            try row.appendRawStyle(style, text_utils.prefixTerminalSafeByWidth(label.items, row.remaining() - 1));
            try row.appendRole(.muted, "…");
        } else try row.appendRawStyle(style, label.items);
    } else {
        // No room for an editable draft: leave the decision label visible.
        const prefix = approvalChoicePrefix(row_index, locale);
        if (prefix.len >= 3) try row.appendEllipsizedRaw(style, prefix[3..], row.remaining());
    }
    if (selected) {
        if (blocked_hint) |hint| {
            if (row.remaining() > paper.InlineCallout.inset_cells + paper.InlineCallout.glyph_cells) {
                try (paper.InlineCallout{ .tone = .warning, .text = std.mem.trimStart(u8, hint, " ") }).write(&row);
            }
        }
    }
    return out.toArrayList();
}

fn appendFileApprovalChoiceLabel(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    request: permission_request.FileApprovalRequest,
    choice_index: u8,
    amendment: ?ApprovalProjection,
    max_width: usize,
    locale: i18n.Locale,
) !void {
    if (amendment) |approval| {
        if (approval.amendmentChoice() == choice_index) {
            try appendFileApprovalAmendmentLabel(
                alloc,
                out,
                choice_index,
                approval.draftForChoice(choice_index),
                approval.draftCursorForChoice(choice_index),
                max_width,
                locale,
            );
            return;
        }
    }
    switch (choice_index) {
        0 => try out.appendSlice(alloc, messages.text(locale, .file_choice_yes)),
        1 => {
            var writer = std.Io.Writer.Allocating.fromArrayList(alloc, out);
            errdefer out.* = writer.toArrayList();
            switch (request.scope) {
                .workspace_files => try messages.format(&writer.writer, locale, .file_choice_always, .{messages.text(locale, .file_scope_workspace)}),
                .external_tree => |root_tail| {
                    // The root is raw terminal-safe data; format only the surrounding chrome.
                    switch (locale) {
                        inline else => |language| try writer.writer.print(
                            comptime std.fmt.comptimePrint(messages.text(language, .file_choice_always), .{messages.text(language, .file_scope_external)}),
                            .{root_tail},
                        ),
                    }
                },
            }
            out.* = writer.toArrayList();
        },
        2 => try out.appendSlice(alloc, messages.text(locale, .file_choice_no)),
        else => {},
    }
}

fn appendFileApprovalAmendmentLabel(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    choice_index: u8,
    draft: []const u8,
    cursor: usize,
    max_width: usize,
    locale: i18n.Locale,
) !void {
    switch (choice_index) {
        0, 2 => try out.appendSlice(alloc, approvalChoicePrefix(choice_index, locale)[3..]),
        else => return,
    }
    if (draft.len == 0) {
        try appendApprovalPlaceholder(alloc, out, approvalAmendmentPlaceholder(choice_index, locale));
        return;
    }
    try appendApprovalDraftToList(
        alloc,
        out,
        draft,
        cursor,
        max_width -| display_width.visibleWidthIgnoringAnsi(out.items),
    );
}

fn appendApprovalDraftToList(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    draft: []const u8,
    cursor: usize,
    max_width: usize,
) !void {
    var writer = std.Io.Writer.Allocating.fromArrayList(alloc, out);
    errdefer out.* = writer.toArrayList();
    try writeApprovalDraft(&writer.writer, draft, cursor, max_width);
    out.* = writer.toArrayList();
}

fn appendApprovalPlaceholder(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    placeholder: []const u8,
) !void {
    var writer = std.Io.Writer.Allocating.fromArrayList(alloc, out);
    try writeApprovalPlaceholder(&writer.writer, placeholder);
    out.* = writer.toArrayList();
}

fn composeFileApprovalHintRow(
    alloc: Allocator,
    amendment: ?ApprovalProjection,
    document_scrollable: bool,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    return composeApprovalHintVariants(alloc, width, approvalHintVariantsFor(amendment, document_scrollable, locale));
}

fn approvalHintVariantsFor(
    approval: ?ApprovalProjection,
    document_scrollable: bool,
    locale: i18n.Locale,
) []const []const u8 {
    const can_amend = if (approval) |prompt|
        prompt.can_amend_selected_choice()
    else
        false;
    return interaction_state.approvalHintVariants(can_amend, document_scrollable, locale);
}

fn composeApprovalHintVariants(alloc: Allocator, width: u16, variants: []const []const u8) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try paper.KeyHintRail.writeVariants(&row, variants);
    return out.toArrayList();
}

fn appendTerminalSafeClipped(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
) !bool {
    const text_width = display_width.visibleWidth(text);
    if (text_width <= width) {
        try out.appendSlice(alloc, text);
        return true;
    }
    if (width == 0) return false;
    const marker = "…";
    const marker_width = display_width.visibleWidth(marker);
    if (width <= marker_width) {
        try out.appendSlice(alloc, marker);
        return false;
    }
    const prefix = text_utils.prefixTerminalSafeByWidth(
        text,
        width - marker_width,
    );
    try out.appendSlice(alloc, prefix);
    try out.appendSlice(alloc, marker);
    return false;
}

fn appendSpacesWithinWidth(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    count: usize,
    remaining: *usize,
) !void {
    const take = @min(count, remaining.*);
    try appendSpaces(alloc, out, take);
    remaining.* -= take;
}

fn appendSpaces(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    count: usize,
) !void {
    try out.appendNTimes(alloc, ' ', count);
}

fn composeApprovalAmendmentPanelRow(
    alloc: Allocator,
    approval: ApprovalProjection,
    choice: u8,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&raw);

    var row: paper.RowBuilder = .init(&raw.writer, width);
    try row.inset(paper.sheet_inset);
    const selection: paper.SelectionRow = .{ .selected = true, .tint = tint, .prefix = approvalChoicePrefix(choice, locale) };
    try selection.writeLead(&row);
    const draft = approval.draftForChoice(choice);
    const draft_width = row.remaining();
    if (draft.len == 0) {
        // The placeholder is instruction text: it ends with `…` rather than
        // being cut silently at the right edge.
        const placeholder = approvalAmendmentPlaceholder(choice, locale);
        if (display_width.visibleWidth(placeholder) <= draft_width) {
            try writeApprovalPlaceholder(&raw.writer, placeholder);
        } else if (draft_width > 1) {
            try writeApprovalPlaceholder(&raw.writer, display_width.prefixByWidth(placeholder, draft_width - 1));
            try raw.writer.writeAll("…");
        }
    } else {
        var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
        if (row.color) try raw.writer.writeAll(selection.labelStyle(&style_buf));
        try writeApprovalDraft(&raw.writer, draft, approval.draftCursorForChoice(choice), draft_width);
    }
    try raw.writer.writeAll(paper.reset_style);
    return raw.toArrayList();
}

const ApprovalDraftWindow = struct {
    before: []const u8,
    cursor_unit: []const u8,
    after: []const u8,
    cursor_visible: bool,
};

fn approvalDraftWindow(
    draft: []const u8,
    cursor: usize,
    max_width: usize,
) ApprovalDraftWindow {
    const safe_cursor = @min(cursor, draft.len);
    if (max_width == 0) {
        return .{
            .before = draft[safe_cursor..safe_cursor],
            .cursor_unit = draft[safe_cursor..safe_cursor],
            .after = draft[safe_cursor..safe_cursor],
            .cursor_visible = false,
        };
    }

    const unit = display_width.displayUnitAt(draft, safe_cursor);
    const show_cursor_unit =
        unit.byte_len > 0 and unit.cell_width > 0 and
        unit.cell_width <= max_width;
    const cursor_width = if (show_cursor_unit) unit.cell_width else 1;
    const cursor_end = if (show_cursor_unit)
        safe_cursor + unit.byte_len
    else
        safe_cursor;

    var before_start: usize = 0;
    var before_width = display_width.visibleWidth(draft[0..safe_cursor]);
    while (before_start < safe_cursor and
        before_width + cursor_width > max_width)
    {
        const leading_unit = display_width.displayUnitAt(draft, before_start);
        before_width -|= leading_unit.cell_width;
        before_start += leading_unit.byte_len;
    }

    const after_width = max_width -| (before_width + cursor_width);
    const after = display_width.prefixByWidth(
        draft[cursor_end..],
        after_width,
    );
    return .{
        .before = draft[before_start..safe_cursor],
        .cursor_unit = if (show_cursor_unit)
            draft[safe_cursor..cursor_end]
        else
            draft[safe_cursor..safe_cursor],
        .after = after,
        .cursor_visible = true,
    };
}

fn writeApprovalDraft(
    writer: *std.Io.Writer,
    draft: []const u8,
    cursor: usize,
    max_width: usize,
) !void {
    const window = approvalDraftWindow(draft, cursor, max_width);
    if (!window.cursor_visible) return;

    try writer.writeAll(window.before);
    try writer.writeAll("\x1b[7m");
    if (window.cursor_unit.len > 0) {
        try writer.writeAll(window.cursor_unit);
    } else {
        try writer.writeByte(' ');
    }
    try writer.writeAll(paper.reset_style);
    if (window.after.len > 0) {
        try writer.writeAll(shared_theme.current().selected_completion_style);
        try writer.writeAll(window.after);
    }
}

fn writeApprovalPlaceholder(writer: *std.Io.Writer, placeholder: []const u8) !void {
    if (placeholder.len == 0) return;
    try writer.writeAll(paper.reset_style);
    try writer.writeAll(shared_theme.roleStyle(.muted));
    try writer.writeAll("\x1b[7m");
    const cursor_end = display_width.displayUnitAt(placeholder, 0).byte_len;
    try writer.writeAll(placeholder[0..cursor_end]);
    try writer.writeAll(paper.reset_style);
    if (placeholder.len > cursor_end) {
        try writer.writeAll(shared_theme.roleStyle(.muted));
        try writer.writeAll(placeholder[cursor_end..]);
    }
}

/// `scratch` backs a formatted label and must not alias the row buffer. An
/// open amendment replaces its choice row separately, so labels depend on the
/// request alone and the panel keeps one row structure while it is open.
fn approvalChoiceLabel(scratch: []u8, request: permission_request.PermissionRequest, choice: u8, locale: i18n.Locale) ![]const u8 {
    if (request.confirmation_only) return switch (choice) {
        0 => messages.text(locale, .choice_confirm),
        1 => messages.text(locale, .choice_cancel),
        else => "",
    };
    return switch (choice) {
        0 => messages.text(locale, .choice_once),
        1 => try approvalAlwaysChoice(scratch, request, request.label, locale),
        2 => messages.text(locale, .choice_deny),
        else => "",
    };
}

fn approvalAmendmentPlaceholder(choice: u8, locale: i18n.Locale) []const u8 {
    return switch (choice) {
        0 => messages.text(locale, .amend_once_placeholder),
        2 => messages.text(locale, .amend_deny_placeholder),
        else => "",
    };
}

fn approvalChoicePrefix(choice: u8, locale: i18n.Locale) []const u8 {
    return switch (choice) {
        0 => messages.text(locale, .choice_once_prefix),
        2 => messages.text(locale, .choice_deny_prefix),
        else => "",
    };
}

pub fn composeInlineApprovalHintRow(
    alloc: Allocator,
    approval: ApprovalProjection,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const variants = if (approval.request.confirmation_only)
        interaction_state.confirmationHintVariants(locale)
    else
        interaction_state.approvalHintVariants(approval.can_amend_selected_choice(), false, locale);
    return composeApprovalHintVariants(alloc, width, variants);
}

const ApprovalTitle = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: *ApprovalTitle, alloc: Allocator) void {
        if (self.owned) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

fn approvalTitle(
    alloc: Allocator,
    origin: permission_request.RequestOrigin,
    owner: ?permission_request.PermissionRequest,
    active_title: []const u8,
    locale: i18n.Locale,
) !ApprovalTitle {
    // Only a background turn's request carries its original request text;
    // foreground and idle decisions keep their ordinary heading.
    const background: ?permission_request.PermissionRequest = if (owner) |request|
        if (request.root_turn_id != 0 and request.root_request != null) request else null
    else
        null;
    if (origin == .active_session and background == null) {
        return .{ .text = active_title };
    }
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&writer);
    if (background) |request| {
        try messages.format(&writer.writer, locale, .request_owner, .{ request.root_turn_id, request.id });
        try writer.writer.writeAll("  ");
        var encoded = try text_utils.encodeTerminalSafe(alloc, request.root_request.?, diff_mod.max_request_projection_bytes);
        defer encoded.deinit(alloc);
        try writer.writer.writeAll(encoded.bytes);
        try writer.writer.writeAll("  ");
    }
    switch (origin) {
        .active_session => try writer.writer.writeAll(active_title),
        .subagent => |child_name| {
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                child_name,
                diff_mod.max_request_projection_bytes,
            );
            defer encoded.deinit(alloc);
            try messages.format(&writer.writer, locale, .title_subagent, .{encoded.bytes});
        },
    }
    const owned = try writer.toOwnedSlice();
    return .{ .text = owned, .owned = owned };
}

/// Which tool family a generic approval belongs to. Desktop is explicit typed
/// request data; it is checked before the MCP arguments preview because
/// desktop approvals also carry their exact action as an arguments preview.
const ApprovalSurface = enum { builtin, dynamic_mcp, desktop_observe, desktop_input };

fn approvalSurface(request: permission_request.PermissionRequest) ApprovalSurface {
    if (request.desktop) |desktop| return switch (desktop.access) {
        .observe => .desktop_observe,
        .input => .desktop_input,
    };
    if (request.tool_arguments_preview != null) return .dynamic_mcp;
    return .builtin;
}

fn approvalKind(label: []const u8, surface: ApprovalSurface, locale: i18n.Locale) []const u8 {
    if (std.mem.startsWith(u8, label, "Remember ") or
        std.mem.startsWith(u8, label, "Revoke saved-session")) return messages.text(locale, .kind_permission_rule);
    switch (surface) {
        .desktop_observe, .desktop_input => return messages.text(locale, .kind_desktop),
        .dynamic_mcp => return messages.text(locale, .kind_mcp_tool),
        .builtin => {},
    }
    if (commandLabelPrefix(label) != null) return messages.text(locale, .kind_command);
    if (std.mem.startsWith(u8, label, "write_file ")) return messages.text(locale, .kind_write_file);
    if (std.mem.startsWith(u8, label, "edit_file ")) return messages.text(locale, .kind_edit_file);
    if (std.mem.startsWith(u8, label, "task ")) return messages.text(locale, .kind_subagent);
    if (std.mem.startsWith(u8, label, "skill ")) return messages.text(locale, .kind_skill);
    return messages.text(locale, .kind_tool);
}

fn approvalQuestion(label: []const u8, surface: ApprovalSurface, locale: i18n.Locale) []const u8 {
    if (std.mem.eql(u8, label, "Remember allow for this saved session")) {
        return messages.text(locale, .question_remember_allow);
    }
    if (std.mem.eql(u8, label, "Remember deny for this saved session")) {
        return messages.text(locale, .question_remember_deny);
    }
    if (std.mem.eql(u8, label, "Revoke saved-session permission rule")) {
        return messages.text(locale, .question_revoke_rule);
    }
    switch (surface) {
        .desktop_observe => return messages.text(locale, .question_desktop_observe),
        .desktop_input => return messages.text(locale, .question_desktop_input),
        .dynamic_mcp => return messages.text(locale, .question_mcp_tool),
        .builtin => {},
    }
    if (commandLabelPrefix(label) != null) return messages.text(locale, .question_command);
    if (std.mem.startsWith(u8, label, "write_file ")) return messages.text(locale, .question_write_file);
    if (std.mem.startsWith(u8, label, "edit_file ")) return messages.text(locale, .question_edit_file);
    if (std.mem.startsWith(u8, label, "task ")) return messages.text(locale, .question_subagent);
    if (std.mem.startsWith(u8, label, "skill ")) return messages.text(locale, .question_skill);
    return messages.text(locale, .question_generic);
}

fn approvalTarget(label: []const u8) []const u8 {
    const prefixes = [_][]const u8{
        "shell.run ",
        "write_file ",
        "edit_file ",
        "task ",
        "skill ",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, label, prefix)) return label[prefix.len..];
    }
    return label;
}

/// The reason body without its label; empty when a command has no reason to
/// state. Request explanations are rendered separately and verbatim.
fn approvalReason(
    buf: []u8,
    label: []const u8,
    target: []const u8,
    surface: ApprovalSurface,
    locale: i18n.Locale,
) ![]const u8 {
    switch (surface) {
        // Desktop labels embed the untrusted window title, so never parse
        // risk/network annotations out of them.
        .desktop_observe => return messages.text(locale, .reason_desktop_observe),
        .desktop_input => return messages.text(locale, .reason_desktop_input),
        .dynamic_mcp, .builtin => {},
    }
    if (approvalAnnotation(target)) |annotation| return annotation;
    if (surface == .dynamic_mcp) return messages.text(locale, .reason_mcp_tool);
    if (commandLabelPrefix(label) != null) {
        if (firstUrlHost(target)) |host| return formatMessage(buf, locale, .reason_network, .{host});
        return "";
    }
    if (std.mem.startsWith(u8, label, "write_file ") or
        std.mem.startsWith(u8, label, "edit_file "))
    {
        return messages.text(locale, .reason_file_change);
    }
    return messages.text(locale, .reason_generic);
}

fn commandTarget(label: []const u8) ?[]const u8 {
    if (commandLabelPrefix(label) == null) return null;
    return approvalActionTarget(approvalTarget(label));
}

pub fn commandTargetForApproval(label: []const u8, command: ?[]const u8) ?[]const u8 {
    return command orelse commandTarget(label);
}

fn approvalAlwaysChoice(scratch: []u8, request: permission_request.PermissionRequest, label: []const u8, locale: i18n.Locale) ![]const u8 {
    if (request.desktop) |desktop| {
        // Name the exact grant Always installs: permission plus app target.
        if (!text_utils.isTerminalSafe(desktop.grant_target)) {
            return messages.text(locale, .choice_always_desktop_fallback);
        }
        return formatMessage(scratch, locale, .choice_always_desktop, .{ desktop.permissionName(), desktop.grant_target });
    }
    if (request.tool_arguments_preview != null) {
        return messages.text(locale, .choice_always_mcp_tool);
    }
    if (commandLabelPrefix(label) != null) return messages.text(locale, .choice_always_command);
    return messages.text(locale, .choice_always_request);
}

fn commandLabelPrefix(label: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, label, "shell.run ")) return "shell.run ";
    return null;
}

fn approvalActionTarget(target: []const u8) []const u8 {
    if (approvalAnnotationStart(target)) |start| return std.mem.trimEnd(u8, target[0..start], " ");
    return target;
}

fn approvalAnnotation(target: []const u8) ?[]const u8 {
    const start = approvalAnnotationStart(target) orelse return null;
    const annotation = target[start..];
    if (std.mem.startsWith(u8, annotation, " (risk: ")) {
        const body = annotation[" (risk: ".len..];
        if (std.mem.endsWith(u8, body, ")")) return body[0 .. body.len - 1];
        return body;
    }
    if (std.mem.startsWith(u8, annotation, " (network: ")) {
        const body = annotation[" (network: ".len..];
        if (std.mem.endsWith(u8, body, ")")) return body[0 .. body.len - 1];
        return body;
    }
    return null;
}

fn approvalAnnotationStart(target: []const u8) ?usize {
    var start: ?usize = null;
    for ([_][]const u8{ " (risk: ", " (network: " }) |marker| {
        const index = std.mem.find(u8, target, marker) orelse continue;
        if (start == null or index < start.?) start = index;
    }
    return start;
}

fn firstUrlHost(text: []const u8) ?[]const u8 {
    const schemes = [_][]const u8{ "https://", "http://" };
    for (schemes) |scheme| {
        if (std.mem.find(u8, text, scheme)) |idx| {
            var host_start = idx + scheme.len;
            if (host_start >= text.len) return null;
            while (host_start < text.len and text[host_start] == '/') host_start += 1;
            var host_end = host_start;
            while (host_end < text.len) : (host_end += 1) {
                switch (text[host_end]) {
                    '/', ':', '?', '#', ' ', '\t', '\n', '\r', '\'', '"', '`' => break,
                    else => {},
                }
            }
            if (host_end > host_start) return text[host_start..host_end];
        }
    }
    return null;
}

fn formatMessage(buf: []u8, locale: i18n.Locale, comptime msg: messages.Msg, args: anytype) std.fmt.BufPrintError![]const u8 {
    return switch (locale) {
        inline else => |language| std.fmt.bufPrint(buf, messages.text(language, msg), args),
    };
}

test "file approval projection windows choices, discloses hidden preview, and gates affirmative on basename width" {
    const preview = diff_mod.FileChangePreview{
        .path = "src/profile.txt",
        .lines = &.{
            .{ .op = .deletion, .old_line = 1, .text = "old one" },
            .{ .op = .addition, .new_line = 1, .text = "new one" },
            .{ .op = .deletion, .old_line = 2, .text = "old two" },
            .{ .op = .addition, .new_line = 2, .text = "new two" },
            .{ .op = .deletion, .old_line = 3, .text = "old three" },
            .{ .op = .addition, .new_line = 3, .text = "new three" },
        },
        .additions = 3,
        .deletions = 3,
        .truncated = false,
    };
    const request: permission_request.FileApprovalRequest = .{ .kind = .edit, .intent = .mutation, .preview = preview, .scope = .workspace_files };
    const constrained = projectFileApproval(request, 0, 96, 8, .en);
    try std.testing.expect(constrained.affirmativeEligible());
    try std.testing.expect(constrained.hidden_preview_count > 0);
    try std.testing.expect(constrained.hidden_preview_disclosed);

    const basename_preview = diff_mod.FileChangePreview{ .path = "src/profile.txt", .path_basename_start = "src/".len, .lines = &.{ .{ .op = .addition, .new_line = 1, .text = "new" }, .{ .op = .deletion, .old_line = 2, .text = "old" } }, .additions = 1, .deletions = 1, .truncated = false };
    const basename_request: permission_request.FileApprovalRequest = .{ .kind = .edit, .intent = .mutation, .preview = basename_preview, .scope = .workspace_files };
    try std.testing.expect(projectFileApproval(basename_request, 0, 96, fileApprovalDesiredRows(basename_preview), .en).affirmativeEligible());
    try std.testing.expect(!projectFileApproval(basename_request, 0, 12, fileApprovalDesiredRows(basename_preview), .en).affirmativeEligible());
}

test "file approval keeps the amendment tail and cursor visible" {
    const alloc = std.testing.allocator;
    const preview = diff_mod.FileChangePreview{
        .path = "note.txt",
        .lines = &.{.{ .op = .addition, .new_line = 1, .text = "after" }},
        .additions = 1,
        .deletions = 0,
        .truncated = false,
    };
    const request: permission_request.FileApprovalRequest = .{
        .kind = .edit,
        .intent = .mutation,
        .preview = preview,
        .scope = .workspace_files,
    };
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "ignored",
        .file = request,
    }));
    _ = try prompt.decision.apply(alloc, .tab, prompt.request.?.amendment_allowed, null);
    try std.testing.expectEqual(
        approval_decision.InsertResult.inserted,
        try prompt.decision.insertAmendmentSlice(
            alloc,
            "BEGIN-012345678901234567890123456789-TAIL_MARKER",
            4096,
        ),
    );

    var row = try composeFileApprovalScreenRow(
        alloc,
        request,
        .active_session,
        0,
        32,
        .{ .choice = 0 },
        true,
        messages.text(.en, .file_resize_to_review),
        false,
        prompt.projection().?,
        .en,
        .{},
    );
    defer row.text.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, row.text.items, "TAIL_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, row.text.items, "\x1b[7m ") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.text.items) <= 32);
}

test "file approval rows never overflow constrained width or height" {
    const alloc = std.testing.allocator;
    const preview = diff_mod.FileChangePreview{ .path = "src/profile.txt", .lines = &.{.{ .op = .addition, .new_line = 1, .text = "new" }}, .additions = 1, .deletions = 0, .truncated = false };
    const request: permission_request.FileApprovalRequest = .{ .kind = .edit, .intent = .mutation, .preview = preview, .scope = .workspace_files };
    for ([_]u16{ 1, 7, 32, 96 }) |width| {
        const projection = projectFileApproval(request, 0, width, 8, .en);
        for (projection.slice()) |kind| {
            var row = try composeFileApprovalRow(alloc, request, &projection, 0, null, width, kind, .en, .{});
            defer row.deinit(alloc);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

test "file approval affirmative readiness requires settled committed geometry" {
    const alloc = std.testing.allocator;
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    const preview = diff_mod.FileChangePreview{ .path = "note.txt", .lines = &.{.{ .op = .addition, .new_line = 1, .text = "after" }}, .additions = 1, .deletions = 0, .truncated = false };
    try std.testing.expect(try prompt.syncRequest(alloc, .{ .id = 41, .label = "ignored", .file = .{ .kind = .edit, .intent = .mutation, .preview = preview, .scope = .workspace_files } }));
    var shell = TranscriptRuntime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .rows = 24, .cols = 96, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer shell.deinit(alloc);
    try std.testing.expect(!fileApprovalAffirmativeReady(&shell, prompt.projection().?));
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{ .top = 1, .top_divider = 1, .input_base = 2, .bottom_divider = fileApprovalDesiredRows(preview), .hint = fileApprovalDesiredRows(preview) };
    try std.testing.expect(fileApprovalAffirmativeReady(&shell, prompt.projection().?));
}

/// Composes every row of the approval panel into one newline-joined buffer,
/// asserting each row fits `width` and that measurement matches painting.
fn composePanelText(alloc: Allocator, prompt: *const ApprovalPrompt, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var panel = try ApprovalPanel.init(alloc, prompt.request.?.view(), width, locale);
    defer panel.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var row_index: u16 = 0;
    while (row_index < panel.rowCount()) : (row_index += 1) {
        var row = try panel.compose(alloc, prompt.projection().?, row_index, .{});
        defer row.deinit(alloc);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try text.appendSlice(alloc, row.items);
        try text.append(alloc, '\n');
    }
    try std.testing.expect(panel.rowCount() <= try approvalPanelRowsAnyLocale(alloc, prompt.request.?.view(), width));
    return text;
}

/// Visible characters only: SGR removed, and row breaks plus wrap
/// indentation removed, so a field split across rows reads as one run.
fn panelVisibleRun(alloc: Allocator, panel: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < panel.len) {
        if (panel[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(panel, index);
            continue;
        }
        if (panel[index] != ' ' and panel[index] != '\n') try out.append(alloc, panel[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn expectPanelContainsWords(panel: []const u8, expected: []const u8) !void {
    // Wrapped rows break between words; the whole field survives in order.
    const alloc = std.testing.allocator;
    const visible = try panelVisibleRun(alloc, panel);
    defer alloc.free(visible);
    const wanted = try panelVisibleRun(alloc, expected);
    defer alloc.free(wanted);
    try std.testing.expect(std.mem.find(u8, visible, wanted) != null);
}

test "approval panel shows bounded terminal-safe tool arguments with ellipsis" {
    const alloc = std.testing.allocator;
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "mcp_fixture_echo",
        .tool_arguments_preview = "{\"text\":\"\x1b\n\xff sentinel\"}",
    }));

    var wide = try composePanelText(alloc, &prompt, 120, .en);
    defer wide.deinit(alloc);
    for ([_][]const u8{
        "MCP tool",
        "Allow this MCP tool call?",
        "This MCP tool needs approval",
        "Arguments for this request: {\"text\":\"\\x1b\\x0a\\xff sentinel\"}",
        "Yes, and don't ask again for this MCP tool",
    }) |expected| try expectPanelContainsWords(wide.items, expected);

    // A large preview is capped at its row budget and ends with `…`; the
    // choices that follow it stay whole.
    var big_prompt = ApprovalPrompt{};
    defer big_prompt.deinit(alloc);
    try std.testing.expect(try big_prompt.syncRequest(alloc, .{
        .label = "mcp_fixture_echo",
        .tool_arguments_preview = "{\"text\":\"" ++ ("x" ** 400) ++ "\"}",
    }));
    var narrow = try composePanelText(alloc, &big_prompt, 40, .en);
    defer narrow.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, narrow.items, "…"));
    try expectPanelContainsWords(narrow.items, "Yes, and don't ask again for this MCP tool");
}

test "approval panel wraps every safety field instead of clipping it" {
    const alloc = std.testing.allocator;
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    const reason = "command may remove files forcefully; safer: inspect targets first";
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "shell.run rm -rf build && zig build -Doptimize=ReleaseSafe (risk: " ++ reason ++ ")",
    }));
    for ([_]u16{ 60, 40, 24 }) |width| {
        for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            var panel = try composePanelText(alloc, &prompt, width, locale);
            defer panel.deinit(alloc);
            try std.testing.expect(std.mem.find(u8, panel.items, "…") == null);
            try expectPanelContainsWords(panel.items, reason);
            try expectPanelContainsWords(panel.items, "rm -rf build && zig build -Doptimize=ReleaseSafe");
            var scratch: [256]u8 = undefined;
            for (0..3) |choice| {
                const label = try approvalChoiceLabel(&scratch, prompt.request.?.view(), @intCast(choice), locale);
                try expectPanelContainsWords(panel.items, choiceText(label));
            }
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, panel.items, "❯"));
        }
    }
}

test "inline command panel wraps the complete target before its controls" {
    const alloc = std.testing.allocator;
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "shell.run printf 'INLINE_COMMAND_START " ++ "x" ** 55 ++ " INLINE_COMMAND_END'",
    }));

    var panel = try composePanelText(alloc, &prompt, 32, .en);
    defer panel.deinit(alloc);
    const visible = try panelVisibleRun(alloc, panel.items);
    defer alloc.free(visible);
    const start = std.mem.find(u8, visible, "INLINE_COMMAND_START") orelse return error.TestExpectedEqual;
    const end = std.mem.find(u8, visible, "INLINE_COMMAND_END") orelse return error.TestExpectedEqual;
    const yes = std.mem.find(u8, visible, "1.Yes") orelse return error.TestExpectedEqual;
    try std.testing.expect(start < end and end < yes);
}

test "inline command rows wrap at word boundaries and keep every hard line" {
    const cases = [_]struct { command: []const u8, width: u16, rows: []const []const u8 }{
        .{ .command = "curl --header alpha --header bravo", .width = 28, .rows = &.{ "curl --header alpha", "--header bravo" } },
        .{ .command = "cat <<'EOF'\nline one\nEOF", .width = 120, .rows = &.{ "cat <<'EOF'", "line one", "EOF" } },
        // Empty hard lines, including a trailing one, stay rows of their own.
        .{ .command = "one\n\nthree\n", .width = 80, .rows = &.{ "one", "", "three", "" } },
    };
    for (cases) |case| {
        var encoded = try projectCommandText(std.testing.allocator, case.command);
        defer encoded.deinit(std.testing.allocator);
        // LF is structural, never encoded.
        try std.testing.expect(std.mem.find(u8, encoded.bytes, "\\x0a") == null);
        var iter = CommandRowIterator.init(encoded.bytes, inlineCommandContentWidth(case.width));
        for (case.rows) |expected| {
            try std.testing.expectEqualStrings(expected, (try iter.next()).?.text);
        }
        try std.testing.expect((try iter.next()) == null);
    }
}

test "approval command projection keeps literal escapes and encodes controls" {
    var projection = try projectCommandText(
        std.testing.allocator,
        "printf '\\x0a'\nprintf '\x1b[31m'\r",
    );
    defer projection.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "printf '\\x0a'\nprintf '\\x1b[31m'\\x0d",
        projection.bytes,
    );
}

test "inline command panel never truncates the complete command" {
    const alloc = std.testing.allocator;
    const command = "printf 'INLINE_UNBOUNDED_COMMAND_START_" ++
        ("x" ** (diff_mod.max_request_projection_bytes + 64)) ++
        "_INLINE_UNBOUNDED_COMMAND_END'";
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{
        .label = "shell.run printf 'INLINE_UNBOUNDED_COMMAND_START...",
        .command = command,
    }));

    var panel = try composePanelText(alloc, &prompt, 4096, .en);
    defer panel.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, panel.items, "INLINE_UNBOUNDED_COMMAND_START_") != null);
    try std.testing.expect(std.mem.find(u8, panel.items, "INLINE_UNBOUNDED_COMMAND_END") != null);
}

test "approval amendment window follows the cursor by display units" {
    const exact = approvalDraftWindow("abc", 1, 3);
    try std.testing.expectEqualStrings("a", exact.before);
    try std.testing.expectEqualStrings("b", exact.cursor_unit);
    try std.testing.expectEqualStrings("c", exact.after);
    try std.testing.expect(exact.cursor_visible);

    const at_end = approvalDraftWindow("abc", 3, 3);
    try std.testing.expectEqualStrings("bc", at_end.before);
    try std.testing.expectEqualStrings("", at_end.cursor_unit);
    try std.testing.expectEqualStrings("", at_end.after);

    const at_start = approvalDraftWindow("abcdef", 0, 3);
    try std.testing.expectEqualStrings("", at_start.before);
    try std.testing.expectEqualStrings("a", at_start.cursor_unit);
    try std.testing.expectEqualStrings("bc", at_start.after);

    const in_middle = approvalDraftWindow("abcdef", 3, 3);
    try std.testing.expectEqualStrings("bc", in_middle.before);
    try std.testing.expectEqualStrings("d", in_middle.cursor_unit);
    try std.testing.expectEqualStrings("", in_middle.after);

    const unicode = approvalDraftWindow("ab漢cd", 2, 3);
    try std.testing.expectEqualStrings("b", unicode.before);
    try std.testing.expectEqualStrings("漢", unicode.cursor_unit);
    try std.testing.expectEqualStrings("", unicode.after);

    const tiny = approvalDraftWindow("ab漢cd", 2, 1);
    try std.testing.expectEqualStrings("", tiny.before);
    try std.testing.expectEqualStrings("", tiny.cursor_unit);
    try std.testing.expectEqualStrings("", tiny.after);
    try std.testing.expect(tiny.cursor_visible);

    const hidden = approvalDraftWindow("abc", 1, 0);
    try std.testing.expect(!hidden.cursor_visible);
}

test "approval panel target row is one terminal-safe line for generic labels" {
    const cases = [_]struct { label: []const u8, width: u16, present: []const []const u8, absent: []const []const u8 }{
        .{ .label = "shell.run curl https://example.com\x1b[31m\n(risk: external)", .width = 120, .present = &.{"\\x1b[31m"}, .absent = &.{"\x1b[31m"} },
        .{ .label = "shell.run cat > ~/Desktop/hello-world.html <<'EOF'\n<!doctype html>\nEOF", .width = 200, .present = &.{ "cat > ~/Desktop/hello-world.html", "EOF" }, .absent = &.{} },
    };
    for (cases) |case| {
        var prompt = ApprovalPrompt{};
        defer prompt.deinit(std.testing.allocator);
        try std.testing.expect(try prompt.syncRequest(std.testing.allocator, .{ .label = case.label }));
        var panel = try composePanelText(std.testing.allocator, &prompt, case.width, .en);
        defer panel.deinit(std.testing.allocator);
        for (case.present) |text| try std.testing.expect(std.mem.find(u8, panel.items, text) != null);
        for (case.absent) |text| try std.testing.expect(std.mem.find(u8, panel.items, text) == null);
    }
}

test "approval panel preserves a command beyond the fixed row buffer" {
    const alloc = std.testing.allocator;
    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(alloc);
    try label.appendSlice(alloc, "shell.run printf '%s' 'LONG_COMMAND_APPROVAL_START");
    try label.appendNTimes(alloc, 'x', row_text.max_top_row_len + 64);
    try label.appendSlice(alloc, "LONG_COMMAND_APPROVAL_END'");

    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    try std.testing.expect(try prompt.syncRequest(alloc, .{ .label = label.items }));
    var panel = try composePanelText(alloc, &prompt, 2048, .en);
    defer panel.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, panel.items, "LONG_COMMAND_APPROVAL_START") != null);
    try std.testing.expect(std.mem.find(u8, panel.items, "LONG_COMMAND_APPROVAL_END") != null);
}

test "desktop approvals render typed chip, question, reason, and the exact Always grant" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        access: permission_request.DesktopApprovalAccess,
        action_json: []const u8,
        question: messages.Msg,
        reason: messages.Msg,
    }{
        .{ .access = .observe, .action_json = "{\"action\":\"observe\"}", .question = .question_desktop_observe, .reason = .reason_desktop_observe },
        .{ .access = .input, .action_json = "{\"action\":\"type\",\"text\":\"hi\"}", .question = .question_desktop_input, .reason = .reason_desktop_input },
    };
    inline for (cases) |case| {
        const permission = switch (case.access) {
            .observe => "desktop(observe)",
            .input => "desktop(input)",
        };
        const label = try std.fmt.allocPrint(alloc, "{s} buildbox/org.example.Editor — Draft (risk: TITLE_TEXT)", .{permission});
        defer alloc.free(label);
        var prompt = ApprovalPrompt{};
        defer prompt.deinit(alloc);
        try std.testing.expect(try prompt.syncRequest(alloc, .{
            .label = label,
            .tool_arguments_preview = case.action_json,
            .desktop = .{ .access = case.access, .grant_target = "buildbox/org.example.Editor" },
            .amendment_allowed = false,
        }));
        for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            var panel = try composePanelText(alloc, &prompt, 200, locale);
            defer panel.deinit(alloc);
            try std.testing.expect(std.mem.find(u8, panel.items, messages.text(locale, .kind_desktop)) != null);
            try std.testing.expect(std.mem.find(u8, panel.items, messages.text(locale, .kind_mcp_tool)) == null);
            try std.testing.expect(std.mem.find(u8, panel.items, messages.text(locale, case.question)) != null);
            try std.testing.expect(std.mem.find(u8, panel.items, messages.text(locale, case.reason)) != null);
            // The title's fake annotation stays in the action, never the reason.
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, panel.items, "TITLE_TEXT"));
            try std.testing.expect(std.mem.find(u8, panel.items, "(risk: TITLE_TEXT)") != null);

            var expected_choice_buf: [256]u8 = undefined;
            const expected_choice = try formatMessage(&expected_choice_buf, locale, .choice_always_desktop, .{ permission, "buildbox/org.example.Editor" });
            try std.testing.expect(std.mem.find(u8, panel.items, choiceText(expected_choice)) != null);
            try std.testing.expect(std.mem.find(u8, panel.items, choiceText(messages.text(locale, .choice_always_mcp_tool))) == null);
        }
    }
}

test "localized file scopes measure terminal cells and preserve root bytes" {
    const alloc = std.testing.allocator;
    const preview = diff_mod.FileChangePreview{ .path = "漢字.txt", .lines = &.{}, .additions = 0, .deletions = 0, .truncated = false };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_]permission_request.FileApprovalScope{ .workspace_files, .{ .external_tree = "…/外部/{raw}" } }) |scope| {
            const request: permission_request.FileApprovalRequest = .{ .kind = .edit, .intent = .mutation, .preview = preview, .scope = scope };
            var label: std.ArrayList(u8) = .empty;
            defer label.deinit(alloc);
            try appendFileApprovalChoiceLabel(alloc, &label, request, 1, null, 200, locale);
            const cells = display_width.visibleWidth(label.items);
            try std.testing.expectEqual(cells, fileApprovalChoiceLabelWidth(request, 1, locale));
            const exact_width: u16 = @intCast(cells + file_approval_choice_prefix_width);
            try std.testing.expect(fileApprovalChoiceLabelFits(request, 1, exact_width, locale));
            try std.testing.expect(!fileApprovalChoiceLabelFits(request, 1, exact_width - 1, locale));
            if (scope == .external_tree) try std.testing.expect(std.mem.find(u8, label.items, "…/外部/{raw}") != null);
            for ([_]u16{ 1, 7, 32, 80 }) |width| {
                var row = try composeFileApprovalScreenRow(alloc, request, .active_session, 0, width, .{ .choice = 1 }, true, messages.text(locale, .file_resize_to_review), false, null, locale, .{});
                defer row.text.deinit(alloc);
                try std.testing.expect(std.unicode.utf8ValidateSlice(row.text.items));
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.text.items) <= width);
            }
        }
    }
}

test "localized amendment cursor paints a complete CJK display unit" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const placeholder = approvalAmendmentPlaceholder(0, locale);
        try writeApprovalPlaceholder(&out.writer, placeholder);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
        const first = display_width.displayUnitAt(placeholder, 0);
        var cursor_buf: [32]u8 = undefined;
        const expected = try std.fmt.bufPrint(&cursor_buf, "\x1b[7m{s}\x1b[0m", .{placeholder[0..first.byte_len]});
        try std.testing.expect(std.mem.find(u8, out.written(), expected) != null);
        try std.testing.expectEqual(display_width.visibleWidth(placeholder), display_width.visibleWidthIgnoringAnsi(out.written()));
    }
}

test "background turn file approval attribution cannot hide the reviewed action" {
    const alloc = std.testing.allocator;
    var prompt: ApprovalPrompt = .{};
    defer prompt.deinit(alloc);
    const file = approval_prompt.approvalFileRequest(.{
        .path = "marker.txt",
        .lines = &.{.{ .op = .addition, .new_line = 1, .text = "after" }},
        .additions = 1,
        .deletions = 0,
        .truncated = false,
    });
    _ = try prompt.syncRequest(alloc, .{
        .id = 7,
        .root_turn_id = 12,
        .root_request = "BG_FILE_A",
        .label = "edit_file marker.txt",
        .file = file,
    });
    for ([_]u16{ 40, 80 }) |width| {
        var header = try composeFileApprovalScreenRow(alloc, file, .active_session, 0, width, .header, true, messages.text(.en, .file_resize_to_review), false, prompt.projection().?, .en, .{});
        defer header.text.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, header.text.items, "Turn 12 / Request 7") != null);
        try std.testing.expect(std.mem.find(u8, header.text.items, "Edit") != null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(header.text.items) <= width);
    }
}

test "background turn approval heading includes a terminal safe original request" {
    const alloc = std.testing.allocator;
    const request: permission_request.PermissionRequest = .{
        .id = 8,
        .root_turn_id = 12,
        .root_request = "BG_APPROVAL_A\x1b[2J",
        .label = "shell.run touch marker",
    };
    var title = try approvalTitle(alloc, .active_session, request, "Permission needed", .en);
    defer title.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, title.text, "Turn 12 / Request 8") != null);
    try std.testing.expect(std.mem.find(u8, title.text, "BG_APPROVAL_A") != null);
    try std.testing.expect(std.mem.findScalar(u8, title.text, 0x1b) == null);
}
