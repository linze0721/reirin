const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const i18n = @import("../i18n/i18n.zig");
const Allocator = std.mem.Allocator;

const display_width = @import("../shared/display_width.zig");
const ansi = @import("presentation/ansi.zig");
const tu = @import("presentation/text_util.zig");
const bp = @import("presentation/block_parse.zig");
const payload = @import("presentation/payload.zig");
const inline_render = @import("presentation/inline_render.zig");
const block_render = @import("presentation/block_render.zig");

/// Terminal presentation is thread-owned; concurrent session streams must not
/// mutate the same hyperlink sequence. Semantic host events contain no OSC ids.
threadlocal var link_id_counter: u32 = 1;

pub const setInlineCodeTheme = ansi.setInlineCodeTheme;
pub const applyTheme = ansi.applyTheme;
pub const writeHorizontalRule = ansi.writeHorizontalRule;

pub const TableColumnAlign = payload.TableColumnAlign;
pub const TablePayload = payload.TablePayload;
pub const CodeBlockPayload = payload.CodeBlockPayload;
pub const TableCompletion = payload.TableCompletion;
pub const CodeBlockCompletion = payload.CodeBlockCompletion;
pub const ThematicRuleCompletion = payload.ThematicRuleCompletion;
pub const MarkdownCompletions = payload.MarkdownCompletions;

/// Allocator-owned assistant output queued for root or child presentation.
pub const Event = union(enum) {
    text: []u8,
    /// Commits the visible failed attempt before the next response starts.
    restarted: []u8,
    table: TablePayload,
    code_block: CodeBlockPayload,
    thematic_rule,

    pub fn clone(self: Event, alloc: Allocator) Allocator.Error!Event {
        return switch (self) {
            .text => |text| .{ .text = try mem_utils.dupe(alloc, text) },
            .restarted => |text| .{ .restarted = try mem_utils.dupe(alloc, text) },
            .table => |table| .{ .table = try table.clone(alloc) },
            .code_block => |block| .{ .code_block = try block.clone(alloc) },
            .thematic_rule => .thematic_rule,
        };
    }

    pub fn requiresTextDrain(self: Event) bool {
        return switch (self) {
            .text => false,
            .restarted, .table, .code_block, .thematic_rule => true,
        };
    }

    pub fn retainedByteCount(self: Event) usize {
        return switch (self) {
            .text, .restarted => |text| text.len,
            .table => |table| blk: {
                var total: usize = table.alignments.len;
                for (table.rows) |row| {
                    total +|= row.cells.len * @sizeOf([]u8);
                    for (row.cells) |cell| total +|= cell.len;
                }
                break :blk total;
            },
            .code_block => |block| block.language.len +| block.code.len,
            .thematic_rule => 1,
        };
    }

    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.*) {
            .text, .restarted => |text| mem_utils.free(alloc, text),
            .table => |*table| table.deinit(alloc),
            .code_block => |*block| block.deinit(alloc),
            .thematic_rule => {},
        }
        self.* = undefined;
    }
};

pub const renderCodeBlockPayload = block_render.renderCodeBlockPayload;
pub const renderTablePayload = block_render.renderTablePayload;
pub const writeTableHeaderCell = block_render.writeTableHeaderCell;

pub fn parseTablePayload(alloc: Allocator, buf: []const u8) !payload.TablePayload {
    return block_render.parseTablePayload(alloc, buf, &link_id_counter);
}

test "assistant presentation event clone owns nested payloads" {
    const alloc = std.testing.allocator;

    var text_source = [_]u8{ 'o', 'k' };
    var text = try (Event{ .text = &text_source }).clone(alloc);
    defer text.deinit(alloc);
    text_source[0] = 'x';
    try std.testing.expectEqualStrings("ok", text.text);

    var restart_source = [_]u8{ 'o', 'k' };
    var restart = try (Event{ .restarted = &restart_source }).clone(alloc);
    defer restart.deinit(alloc);
    restart_source[0] = 'x';
    try std.testing.expectEqualStrings("ok", restart.restarted);
    try std.testing.expect(restart.requiresTextDrain());
    try std.testing.expectEqual(@as(usize, 2), restart.retainedByteCount());

    var block_source = [_]u8{ 'z', 'i', 'g' };
    var block = try (Event{ .code_block = .{
        .language = @constCast("zig"),
        .code = &block_source,
    } }).clone(alloc);
    defer block.deinit(alloc);
    block_source[0] = 'b';
    try std.testing.expectEqualStrings("zig", block.code_block.language);
    try std.testing.expectEqualStrings("zig", block.code_block.code);

    var table = try parseTablePayload(alloc, "| Name |\n|---|\n| api |\n");
    defer table.deinit(alloc);
    const source_cell = table.rows[1].cells[0].ptr;
    var table_event = try (Event{ .table = table }).clone(alloc);
    defer table_event.deinit(alloc);
    try std.testing.expectEqualStrings("api", table_event.table.rows[1].cells[0]);
    try std.testing.expect(table_event.table.rows[1].cells[0].ptr != source_cell);
}

const isPipeLine = bp.isPipeLine;
const max_link_url_bytes = ansi.max_link_url_bytes;
const horizontal_rule_width = ansi.horizontal_rule_width;
const table_horiz = ansi.table_horiz;

const Footnote = struct {
    label: []u8,
    number: ?usize = null,
    body: std.ArrayList(u8) = .empty,
    has_definition: bool = false,

    fn deinit(self: *Footnote, alloc: Allocator) void {
        mem_utils.free(alloc, self.label);
        self.body.deinit(alloc);
    }
};

const ActiveFootnote = struct {
    index: usize,
    append_body: bool,
};

pub const MarkdownProcessor = struct {
    locale: i18n.Locale = .en,
    line_buf: std.ArrayList(u8) = .empty,
    pending_top_level_line: std.ArrayList(u8) = .empty,
    pipe_buf: std.ArrayList(u8) = .empty,
    code_buf: std.ArrayList(u8) = .empty,
    code_language: std.ArrayList(u8) = .empty,
    in_code_block: bool = false,
    /// Set for fenced blocks; null while inside an indented code block.
    code_fence: ?bp.CodeFence = null,
    in_pipe_block: bool = false,
    pipe_last_line_has_lf: bool = false,
    active_blockquote: ?bp.BlockquotePrefix = null,
    active_definition: bool = false,
    footnotes: std.ArrayList(Footnote) = .empty,
    active_footnote: ?ActiveFootnote = null,
    next_footnote_number: usize = 0,
    previous_line_was_blank: bool = true,
    /// Bytes of `line_buf` already emitted as plain prose before the line's
    /// newline arrived. The rest of that line renders as paragraph text.
    line_streamed: usize = 0,

    pub fn deinit(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.deinit(alloc);
        self.pending_top_level_line.deinit(alloc);
        self.pipe_buf.deinit(alloc);
        self.code_buf.deinit(alloc);
        self.code_language.deinit(alloc);
        self.deinitFootnotes(alloc);
    }

    pub fn reset(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.clearAndFree(alloc);
        self.pending_top_level_line.clearAndFree(alloc);
        self.pipe_buf.clearAndFree(alloc);
        self.code_buf.clearAndFree(alloc);
        self.code_language.clearAndFree(alloc);
        self.deinitFootnotes(alloc);
        self.in_code_block = false;
        self.code_fence = null;
        self.in_pipe_block = false;
        self.pipe_last_line_has_lf = false;
        self.active_blockquote = null;
        self.active_definition = false;
        self.active_footnote = null;
        self.next_footnote_number = 0;
        self.previous_line_was_blank = true;
        self.line_streamed = 0;
    }

    pub fn push(self: *MarkdownProcessor, alloc: Allocator, input: []const u8, out: *std.ArrayList(u8)) !void {
        try self.pushWithCompletions(alloc, input, out, .{});
    }

    pub fn pushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        for (input) |byte| {
            if (byte == '\n') {
                const line_end = self.line_buf.items.len - @intFromBool(
                    self.line_buf.items.len > 0 and self.line_buf.items[self.line_buf.items.len - 1] == '\r',
                );
                try self.finishLine(alloc, self.line_buf.items[0..line_end], true, out, completions);
                self.line_buf.clearRetainingCapacity();
            } else {
                try self.line_buf.append(alloc, byte);
            }
        }
        try self.streamPartialLine(alloc, out);
    }

    fn finishLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        if (self.line_streamed == 0) return self.handleLine(alloc, line, line_has_lf, out, completions);
        const rest = line[self.line_streamed..];
        self.line_streamed = 0;
        self.previous_line_was_blank = false;
        const fs = self.footnoteSink();
        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(rest, line_has_lf), out, false, &fs, &link_id_counter, self.locale);
        try out.append(alloc, '\n');
    }

    /// Emits the unfinished paragraph line up to its last word break before
    /// any inline markup, so slow single-paragraph streams appear as they
    /// arrive instead of waiting for a newline. Lines that may still become a
    /// block (heading, list, quote, fence, table, indented code) wait for
    /// their newline, as does text from the first markup byte on, because
    /// its styling can depend on bytes that have not arrived.
    fn streamPartialLine(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        const line = self.line_buf.items;
        if (line.len <= self.line_streamed) return;
        if (self.in_code_block or self.in_pipe_block or self.active_blockquote != null or
            self.active_definition or self.active_footnote != null)
        {
            return;
        }
        if (self.line_streamed == 0) {
            if (!startsPlainProse(line)) return;
            // A line starting with a letter is neither a setext underline nor
            // a definition, so the held previous line is final.
            try self.flushPendingTopLevelLine(alloc, out);
        }
        var limit = std.mem.findAny(u8, line, "*_~`[]!<>&\\|") orelse line.len;
        if (std.mem.find(u8, line[0..limit], "://")) |scheme| limit = scheme;
        const end = (std.mem.findLastAny(u8, line[0..limit], " \t") orelse return) + 1;
        if (end <= self.line_streamed) return;
        try out.appendSlice(alloc, line[self.line_streamed..end]);
        self.line_streamed = end;
    }

    fn startsPlainProse(line: []const u8) bool {
        if (std.mem.startsWith(u8, line, "\xe2\x80\xa2")) return false;
        return std.ascii.isAlphabetic(line[0]) or line[0] >= 0x80;
    }

    pub fn flush(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        try self.flushWithCompletions(alloc, out, .{});
    }

    pub fn flushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        defer self.active_blockquote = null;
        defer self.active_definition = false;
        defer self.active_footnote = null;
        const had_partial_line = self.line_buf.items.len > 0;
        const len_before = out.items.len;
        if (self.line_buf.items.len > 0) {
            try self.finishLine(alloc, self.line_buf.items, false, out, completions);
            self.line_buf.clearRetainingCapacity();
        }
        try self.flushPendingTopLevelLine(alloc, out);
        if (had_partial_line and out.items.len > len_before and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (self.in_pipe_block) try self.finalizePipeBlock(alloc, out, completions.table);
        if (self.in_code_block) {
            try self.finalizeCodeBlock(alloc, out, completions.code);
            self.in_code_block = false;
            self.code_fence = null;
        }
        try self.flushFootnotes(alloc, out);
    }

    fn handleLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        const fs = self.footnoteSink();
        defer self.previous_line_was_blank = tu.isBlankMarkdownLine(line);

        if (self.in_code_block) {
            self.active_definition = false;
            if (self.code_fence) |fence| {
                if (bp.closesCodeFence(line, fence)) {
                    try self.finalizeCodeBlock(alloc, out, completions.code);
                    self.in_code_block = false;
                    self.code_fence = null;
                    return;
                }
            } else if (!tu.isBlankMarkdownLine(line) and !bp.hasIndentedCodePrefix(line)) {
                try self.finalizeCodeBlock(alloc, out, completions.code);
                self.in_code_block = false;
                try self.handleLine(alloc, line, line_has_lf, out, completions);
                return;
            }
            const code_line = if (self.code_fence) |fence|
                bp.stripFenceIndent(line, fence.indent)
            else if (!tu.isBlankMarkdownLine(line))
                bp.deindentCodeLine(line)
            else
                line;
            try self.appendCodeLine(alloc, code_line, line_has_lf, out, completions.code);
            return;
        }

        if (self.in_pipe_block) {
            self.active_definition = false;
            if (bp.isPipeLine(line) and self.pipe_buf.items.len + line.len + 1 <= ansi.max_pipe_buffer_bytes) {
                try self.pipe_buf.appendSlice(alloc, line);
                try self.pipe_buf.append(alloc, '\n');
                self.pipe_last_line_has_lf = line_has_lf;
                return;
            }
            try self.finalizePipeBlock(alloc, out, completions.table);
        }

        if (self.active_footnote) |active| {
            if (bp.footnoteContinuationBody(line)) |body| {
                if (active.append_body) {
                    var note = &self.footnotes.items[active.index];
                    try note.body.append(alloc, '\n');
                    try note.body.appendSlice(alloc, body);
                }
                return;
            }
            self.active_footnote = null;
        }

        if (bp.parseFootnoteDefinition(line)) |definition| {
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
            try self.beginFootnoteDefinition(alloc, definition);
            return;
        }

        if (completions.thematic_rule != null and self.pending_top_level_line.items.len > 0) {
            if (bp.parseSetextUnderline(line)) |level| {
                self.active_definition = false;
                try block_render.writeHeading(alloc, level, tu.withoutTerminalHardBreakMarker(self.pending_top_level_line.items, true), out, &fs, &link_id_counter, self.locale);
                try out.append(alloc, '\n');
                self.pending_top_level_line.clearRetainingCapacity();
                return;
            }
            if (bp.definitionMarkerBody(line)) |body| {
                try self.flushPendingTopLevelLine(alloc, out);
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, &link_id_counter, self.locale);
                self.active_definition = true;
                return;
            }
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
        }

        if (self.active_blockquote) |blockquote| {
            self.active_definition = false;
            if (bp.isLazyBlockquoteContinuation(line)) {
                try block_render.writeBlockquoteLine(alloc, blockquote, line, line_has_lf, out, &fs, &link_id_counter, self.locale);
                try out.append(alloc, '\n');
                return;
            }
            self.active_blockquote = null;
        }

        // An indented list marker continues a list, except that a plus sign in
        // indented-code position stays code so diff-style lines are preserved.
        const indented_list_item = bp.hasIndentedCodePrefix(line) and
            (bp.parseUnorderedList(line) != null or bp.parseOrderedList(line) != null);
        const plus_in_code_position = indented_list_item and self.previous_line_was_blank and tu.leftTrim(line)[0] == '+';
        if (indented_list_item and !plus_in_code_position) {
            self.active_definition = false;
            try self.processLine(alloc, line, line_has_lf, out);
            try out.append(alloc, '\n');
            return;
        }

        if (self.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = null;
            self.code_language.clearRetainingCapacity();
            try self.appendCodeLine(alloc, bp.deindentCodeLine(line), line_has_lf, out, completions.code);
            return;
        }

        if (bp.isPipeLine(line)) {
            self.active_definition = false;
            self.in_pipe_block = true;
            try self.pipe_buf.appendSlice(alloc, line);
            try self.pipe_buf.append(alloc, '\n');
            self.pipe_last_line_has_lf = line_has_lf;
            return;
        }

        if (bp.parseCodeFence(line)) |fence| {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = fence;
            self.code_language.clearRetainingCapacity();
            try self.code_language.appendSlice(alloc, bp.codeFenceLanguage(line));
            return;
        }

        if (self.active_definition) {
            if (bp.definitionMarkerBody(line)) |body| {
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, &link_id_counter, self.locale);
                return;
            }
        }
        self.active_definition = false;

        if (line_has_lf and completions.thematic_rule != null and bp.isSetextCandidate(line)) {
            try self.pending_top_level_line.appendSlice(alloc, line);
            return;
        }

        if (bp.isHorizontalRule(line)) {
            if (completions.thematic_rule) |completion| {
                try completion.deliver(completion.ctx, out);
                return;
            }
        }

        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn appendCodeLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        if (completion != null) {
            try self.code_buf.appendSlice(alloc, line);
            try self.code_buf.append(alloc, '\n');
            return;
        }
        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn flushPendingTopLevelLine(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.pending_top_level_line.items.len == 0) return;
        try self.processLine(alloc, self.pending_top_level_line.items, true, out);
        try out.append(alloc, '\n');
        self.pending_top_level_line.clearRetainingCapacity();
    }

    fn processLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
    ) !void {
        const fs = self.footnoteSink();
        if (self.in_code_block) {
            try ansi.writeRule(alloc, out, ansi.vertical_rule_prefix);
            try out.appendSlice(alloc, line);
            return;
        }

        if (bp.isHorizontalRule(line)) {
            try ansi.writeHorizontalRule(alloc, out);
            return;
        }

        if (bp.parseHeader(tu.withoutTerminalHardBreakMarker(line, line_has_lf))) |header| {
            try block_render.writeHeading(alloc, header.level, header.content, out, &fs, &link_id_counter, self.locale);
            return;
        }

        if (bp.parseBlockquote(line)) |parsed| {
            const blockquote = bp.BlockquotePrefix{
                .indent = parsed.indent.len,
                .depth = parsed.depth,
            };
            self.active_blockquote = if (bp.isBlockquoteParagraph(parsed.content)) blockquote else null;
            try block_render.writeBlockquoteLine(alloc, blockquote, parsed.content, line_has_lf, out, &fs, &link_id_counter, self.locale);
            return;
        }

        if (try block_render.writeListLine(alloc, line, line_has_lf, out, &fs, &link_id_counter, self.locale)) return;

        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(line, line_has_lf), out, false, &fs, &link_id_counter, self.locale);
    }

    fn finalizePipeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        const fs = self.footnoteSink();
        defer {
            self.pipe_buf.clearRetainingCapacity();
            self.in_pipe_block = false;
            self.pipe_last_line_has_lf = false;
        }

        if (bp.isValidTable(self.pipe_buf.items)) {
            if (completion) |sink| {
                var table = try block_render.parseTablePayloadWithFootnotes(alloc, self.pipe_buf.items, &fs, &link_id_counter, self.locale);
                errdefer table.deinit(alloc);
                try sink.deliver(sink.ctx, table, out);
                return;
            }
            try block_render.renderTable(alloc, self.pipe_buf.items, out, &fs, &link_id_counter, self.locale);
            return;
        }

        var start: usize = 0;
        while (start < self.pipe_buf.items.len) {
            const end = std.mem.indexOfScalarPos(u8, self.pipe_buf.items, start, '\n') orelse self.pipe_buf.items.len;
            const line_has_lf = if (end + 1 == self.pipe_buf.items.len) self.pipe_last_line_has_lf else true;
            try self.processLine(alloc, self.pipe_buf.items[start..end], line_has_lf, out);
            if (line_has_lf) try out.append(alloc, '\n');
            start = end + 1;
        }
    }

    fn finalizeCodeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        defer {
            self.code_buf.clearRetainingCapacity();
            self.code_language.clearRetainingCapacity();
        }

        const sink = completion orelse return;
        var language: ?[]u8 = try mem_utils.dupe(alloc, self.code_language.items);
        errdefer if (language) |owned| mem_utils.free(alloc, owned);
        const code = try mem_utils.dupe(alloc, self.code_buf.items);
        var block = payload.CodeBlockPayload{
            .language = language.?,
            .code = code,
        };
        language = null;
        errdefer block.deinit(alloc);
        try sink.deliver(sink.ctx, block, out);
    }

    fn deinitFootnotes(self: *MarkdownProcessor, alloc: Allocator) void {
        for (self.footnotes.items) |*note| note.deinit(alloc);
        self.footnotes.clearAndFree(alloc);
    }

    fn findOrAppendFootnote(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        for (self.footnotes.items, 0..) |note, index| {
            if (std.mem.eql(u8, note.label, label)) return index;
        }

        const owned_label = try mem_utils.dupe(alloc, label);
        errdefer mem_utils.free(alloc, owned_label);
        try self.footnotes.append(alloc, .{ .label = owned_label });
        return self.footnotes.items.len - 1;
    }

    fn footnoteSink(self: *MarkdownProcessor) payload.FootnoteSink {
        return .{ .ctx = self, .register = registerFootnoteThunk };
    }

    fn registerFootnoteReference(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        const index = try self.findOrAppendFootnote(alloc, label);
        if (self.footnotes.items[index].number == null) {
            self.next_footnote_number += 1;
            self.footnotes.items[index].number = self.next_footnote_number;
        }
        return self.footnotes.items[index].number.?;
    }

    fn beginFootnoteDefinition(
        self: *MarkdownProcessor,
        alloc: Allocator,
        definition: bp.ParsedFootnoteDefinition,
    ) !void {
        const index = try self.findOrAppendFootnote(alloc, definition.label);
        const note = &self.footnotes.items[index];
        if (note.has_definition) {
            self.active_footnote = .{ .index = index, .append_body = false };
            return;
        }
        try note.body.appendSlice(alloc, definition.body);
        note.has_definition = true;
        self.active_footnote = .{ .index = index, .append_body = true };
    }

    fn flushFootnotes(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        const fs = self.footnoteSink();
        defer self.deinitFootnotes(alloc);
        defer self.next_footnote_number = 0;

        var has_note = false;
        for (self.footnotes.items) |note| {
            if (note.number != null and note.has_definition) {
                has_note = true;
                break;
            }
        }
        if (!has_note) return;

        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (out.items.len > 0) {
            try out.appendSlice(alloc, "\n\n");
        } else {
            try out.append(alloc, '\n');
        }

        var number: usize = 1;
        while (number <= self.next_footnote_number) : (number += 1) {
            for (self.footnotes.items) |*note| {
                if (note.number != number or !note.has_definition) continue;
                try block_render.writeFootnoteDefinitionMarker(alloc, out, number);
                try block_render.writeFootnoteBody(alloc, note.body.items, out, &fs, number, &link_id_counter, self.locale);
                break;
            }
        }
    }
};

fn registerFootnoteThunk(ctx: *anyopaque, alloc: Allocator, label: []const u8) anyerror!usize {
    const self: *MarkdownProcessor = @ptrCast(@alignCast(ctx));
    return self.registerFootnoteReference(alloc, label);
}

/// Counts thematic rules delivered through a completion.
const RuleCapture = struct {
    calls: usize = 0,

    fn deliver(raw: *anyopaque, _: *std.ArrayList(u8)) !void {
        const self: *RuleCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }

    fn completion(self: *RuleCapture) ThematicRuleCompletion {
        return .{ .ctx = self, .deliver = deliver };
    }
};

/// Keeps the last code block delivered through a completion.
const CodeCapture = struct {
    block: ?CodeBlockPayload = null,

    fn deinit(self: *CodeCapture) void {
        if (self.block) |*block| block.deinit(std.testing.allocator);
    }

    fn deliver(raw: *anyopaque, block: CodeBlockPayload, _: *std.ArrayList(u8)) !void {
        const self: *CodeCapture = @ptrCast(@alignCast(raw));
        self.block = block;
    }

    fn completion(self: *CodeCapture) CodeBlockCompletion {
        return .{ .ctx = self, .deliver = deliver };
    }
};

// The fixtures assert which role is painted, not the RGB or indexed values.
const test_theme = @import("../shared/theme.zig").reirin_dark;
const test_fg_close = "\x1b[39m";
const test_rail = test_theme.divider_style ++ "│ " ++ test_fg_close;
const test_task_done = test_theme.task_completed_open ++ "✓" ++ test_fg_close;
const test_link_open = test_theme.link_style ++ "\x1b[4m";
const test_link_close = "\x1b[24m" ++ test_fg_close ++ "\x1b]8;;\x1b\\";

test "markdown streams an unfinished paragraph line before its newline" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "Here is a", &out);
    try std.testing.expectEqualStrings("Here is ", out.items);
    try processor.push(alloc, " streamed answer", &out);
    try std.testing.expectEqualStrings("Here is a streamed ", out.items);
    // Markup holds the rest of the line until the newline renders it.
    try processor.push(alloc, " with **bold", &out);
    try std.testing.expectEqualStrings("Here is a streamed answer with ", out.items);
    try processor.push(alloc, "** text.\n", &out);
    try std.testing.expectEqualStrings(
        "Here is a streamed answer with \x1b[1mbold\x1b[22m text.\n",
        out.items,
    );
}

test "inline links, images, autolinks, and bare URLs emit OSC 8 hyperlinks around their visible label" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        before: []const u8 = "",
        url: []const u8,
        label: []const u8,
        after: []const u8 = "\n",
    }{
        .{ .input = "[w](https://en.wikipedia.org/wiki/Foo_(bar)) tail\n", .url = "https://en.wikipedia.org/wiki/Foo_(bar)", .label = "w", .after = " tail\n" },
        .{ .input = "[t](https://example.com \"Title text\")\n", .url = "https://example.com", .label = "t" },
        .{ .input = "[s](https://example.com/s 'single')\n", .url = "https://example.com/s", .label = "s" },
        .{ .input = "[a](<https://example.com/a b>)\n", .url = "https://example.com/a b", .label = "a" },
        .{ .input = "[docs \\*literal\\*](https://example.com)\n", .url = "https://example.com", .label = "docs *literal*" },
        .{ .input = "![architecture \\*diagram\\*](https://example.com/diagram.png)\n", .url = "https://example.com/diagram.png", .label = "▧ architecture *diagram*" },
        .{ .input = "visit https://example.com/docs, now\n", .before = "visit ", .url = "https://example.com/docs", .label = "https://example.com/docs", .after = ", now\n" },
        .{ .input = "see <https://example.com/docs\\_literal>\n", .before = "see ", .url = "https://example.com/docs\\_literal", .label = "https://example.com/docs\\_literal" },
        .{ .input = "<dev@example.com>\n", .url = "mailto:dev@example.com", .label = "dev@example.com" },
        .{ .input = "<git+ssh://example.com/repo>\n", .url = "git+ssh://example.com/repo", .label = "git+ssh://example.com/repo" },
        .{ .input = "**https://bold.example** tail\n", .before = "\x1b[1m", .url = "https://bold.example", .label = "https://bold.example", .after = "\x1b[22m tail\n" },
        .{ .input = "*https://italic.example* tail\n", .before = "\x1b[3m", .url = "https://italic.example", .label = "https://italic.example", .after = "\x1b[23m tail\n" },
        .{ .input = "~~https://strike.example~~ tail\n", .before = "\x1b[9m", .url = "https://strike.example", .label = "https://strike.example", .after = "\x1b[29m tail\n" },
        .{ .input = "_https://example.com/snake_case_ tail\n", .before = "\x1b[3m", .url = "https://example.com/snake_case", .label = "https://example.com/snake_case", .after = "\x1b[23m tail\n" },
        .{ .input = "__https://example.com/snake_case__ tail\n", .before = "\x1b[1m", .url = "https://example.com/snake_case", .label = "https://example.com/snake_case", .after = "\x1b[22m tail\n" },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        const id_before = link_id_counter;
        try processor.push(alloc, case.input, &out);

        var expected_buf: [1024]u8 = undefined;
        const expected = try std.fmt.bufPrint(
            &expected_buf,
            "{s}\x1b]8;id=reirin-{d};{s}\x1b\\" ++ test_link_open ++ "{s}" ++ test_link_close ++ "{s}",
            .{ case.before, id_before, case.url, case.label, case.after },
        );
        try std.testing.expectEqualStrings(expected, out.items);
    }
}

test "malformed, escaped, oversized, and excluded link candidates render literally without OSC 8" {
    const alloc = std.testing.allocator;

    var oversized_url: [max_link_url_bytes + 1]u8 = undefined;
    @memset(&oversized_url, 'a');
    var image_buf: [max_link_url_bytes + 16]u8 = undefined;
    const oversized_image = try std.fmt.bufPrint(&image_buf, "![alt]({s})\n", .{oversized_url[0..]});
    var link_buf: [max_link_url_bytes + 32]u8 = undefined;
    const oversized_link = try std.fmt.bufPrint(&link_buf, "see [x]({s}) end\n", .{oversized_url[0..]});
    var bare_buf: [max_link_url_bytes + 16]u8 = undefined;
    const oversized_bare = try std.fmt.bufPrint(&bare_buf, "https://{s}\n", .{oversized_url[0..]});

    // The mailto: prefix counts toward the destination cap.
    const suffix = "@a.com";
    var local: [max_link_url_bytes]u8 = undefined;
    @memset(&local, 'a');
    const local_len = max_link_url_bytes - "mailto:".len - suffix.len + 1;
    var email_buf: [max_link_url_bytes + 32]u8 = undefined;
    const oversized_email = try std.fmt.bufPrint(&email_buf, "<{s}{s}>\n", .{ local[0..local_len], suffix });

    // A null `expected` means the output equals the input.
    const cases = [_]struct { input: []const u8, expected: ?[]const u8 = null }{
        .{ .input = "[u](https://e.com/(x) [v](https://e.com/a b) [w](https://e.com \"open)\n" },
        .{ .input = "see [docs](https://example.com missing close\n" },
        .{ .input = "list [1, 2, 3] of items\n" },
        .{ .input = "see [docs]() now\n" },
        .{
            .input = "\\![alt](https://example.com/diagram.png) and \\!\n",
            .expected = "![alt](https://example.com/diagram.png) and !\n",
        },
        .{ .input = "![alt](https://example.com/diagram.png\n" },
        .{ .input = "![alt](https://example.com/\x1bdiagram.png)\n" },
        .{ .input = oversized_image },
        .{ .input = oversized_link },
        .{ .input = oversized_bare },
        .{ .input = oversized_email },
        .{
            .input = "`https://code.example` wordhttps://word.example <<https://angle.example>>\n",
            .expected = test_theme.inline_code_open ++ "https://code.example" ++ test_fg_close ++ " wordhttps://word.example <<https://angle.example>>\n",
        },
        .{
            .input = "<not-an-autolink https://inner.example>\n" ++
                "\\<not-an-autolink https://inner.example>\n" ++
                "<<https://inner.example>>\n" ++
                "<[inner](https://inner.example)>\n" ++
                "<[inner](https://one.example) https://two.example>\n" ++
                "\\<https://escaped.example>\n" ++
                "<a:x> <dev@bad-.example> <https://has space>\n" ++
                "<not-an-autolink https://unterminated.example\n" ++
                "`<https://code.example>`\n",
            .expected = "<not-an-autolink https://inner.example>\n" ++
                "<not-an-autolink https://inner.example>\n" ++
                "<<https://inner.example>>\n" ++
                "<[inner](https://inner.example)>\n" ++
                "<[inner](https://one.example) https://two.example>\n" ++
                "<https://escaped.example>\n" ++
                "<a:x> <dev@bad-.example> <https://has space>\n" ++
                "<not-an-autolink https://unterminated.example\n" ++
                test_theme.inline_code_open ++ "<https://code.example>" ++ test_fg_close ++ "\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected orelse case.input, out.items);
        try std.testing.expect(std.mem.find(u8, out.items, "\x1b]8;") == null);
    }
}

test "markdown images preserve code isolation and chunk buffering and only the heading link is underlined" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "`![literal](https://example.com/literal.png)`\n", &out);
    try std.testing.expectEqualStrings(
        test_theme.inline_code_open ++ "![literal](https://example.com/literal.png)" ++ test_fg_close ++ "\n",
        out.items,
    );
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b]8;") == null);

    out.clearRetainingCapacity();
    try processor.push(alloc, "![architecture", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, "](https://example.com/diagram.png)\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "▧ architecture") != null);

    out.clearRetainingCapacity();
    const id_before = link_id_counter;
    try processor.push(alloc, "# before ![diagram](https://example.com/diagram.png) after\n", &out);
    var expected_buf: [512]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        test_theme.hint_style ++ "\x1b[1mbefore \x1b]8;id=reirin-{d};https://example.com/diagram.png\x1b\\" ++
            test_link_open ++ "▧ diagram" ++ test_link_close ++ " after\x1b[22m" ++ test_fg_close ++ "\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "headings use weight and ink tone without underlines and preserve inherited italic" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, "# One\n## Two\n### Three *em* tail\n#### Four\n", &out);
    try std.testing.expectEqualStrings(
        test_theme.hint_style ++ "\x1b[1mOne\x1b[22m" ++ test_fg_close ++ "\n" ++
            test_theme.system_notice_text_style ++ "\x1b[1mTwo\x1b[22m" ++ test_fg_close ++ "\n" ++
            // Closing the inline span reopens the heading's own italic.
            test_theme.system_notice_text_style ++ "\x1b[3mThree \x1b[3mem\x1b[23m\x1b[3m tail\x1b[23m" ++ test_fg_close ++ "\n" ++
            test_theme.dim_style ++ "\x1b[3mFour\x1b[23m" ++ test_fg_close ++ "\n",
        out.items,
    );
}

test "table payload cells render markdown images by visible label, links with shared OSC 8 ids, and headers with outer bold" {
    const alloc = std.testing.allocator;
    const id_before = link_id_counter;

    var first = try parseTablePayload(
        alloc,
        "| Link |\n" ++
            "|------|\n" ++
            "| [first](https://first.example) |\n",
    );
    defer first.deinit(alloc);

    var second = try parseTablePayload(
        alloc,
        "| Link |\n" ++
            "|------|\n" ++
            "| [second](https://second.example) |\n",
    );
    defer second.deinit(alloc);

    var first_id_buf: [64]u8 = undefined;
    const first_id = try std.fmt.bufPrint(&first_id_buf, "\x1b]8;id=reirin-{d};https://first.example", .{id_before});
    try std.testing.expect(std.mem.indexOf(u8, first.rows[1].cells[0], first_id) != null);

    var second_id_buf: [64]u8 = undefined;
    const second_id = try std.fmt.bufPrint(&second_id_buf, "\x1b]8;id=reirin-{d};https://second.example", .{id_before +% 1});
    try std.testing.expect(std.mem.indexOf(u8, second.rows[1].cells[0], second_id) != null);

    var images = try parseTablePayload(
        alloc,
        "| Asset | Status |\n" ++
            "| --- | --- |\n" ++
            "| ![diagram](https://example.com/diagram.png) | ready |\n",
    );
    defer images.deinit(alloc);
    const cell = images.rows[1].cells[0];
    try std.testing.expect(std.mem.indexOf(u8, cell, "▧ diagram") != null);
    try std.testing.expect(std.mem.indexOf(u8, cell, "![diagram]") == null);
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi("▧ diagram"),
        display_width.visibleWidthIgnoringAnsi(cell),
    );

    var strong_header = try parseTablePayload(
        alloc,
        "| prefix __strong__ suffix |\n" ++
            "|------|\n" ++
            "| value |\n",
    );
    defer strong_header.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try renderTablePayload(alloc, strong_header, &out);
    try std.testing.expect(std.mem.indexOf(
        u8,
        out.items,
        "\x1b[1mprefix \x1b[1mstrong\x1b[22m\x1b[1m suffix\x1b[22m",
    ) != null);
}

test "backslash escapes and terminal hard-break markers render per block context" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "literal \\*em\\* \\*\\*bold\\*\\* \\_italic\\_ \\_\\_strong\\_\\_ \\~\\~strike\\~\\~ \\`code\\` \\[docs](https://example.com) \\\\ \\| \\! \\# \\>\n",
            .expected = "literal *em* **bold** _italic_ __strong__ ~~strike~~ `code` [docs](https://example.com) \\ | ! # >\n",
        },
        .{
            .input = "plain\\\n" ++
                "# heading\\\n" ++
                "- list\\\n" ++
                "> quote\\\n" ++
                "two\\\\\n" ++
                "three\\\\\\\n",
            .expected = "plain\n" ++
                test_theme.hint_style ++ "\x1b[1mheading\x1b[22m" ++ test_fg_close ++ "\n" ++
                "\x1b[2m• \x1b[22mlist\n" ++
                test_rail ++ "quote\n" ++
                test_rail ++ "two\\\n" ++
                test_rail ++ "three\\\n",
        },
        .{ .input = "```\ncode\\\n```\n", .expected = test_rail ++ "code\\\n" },
        .{ .input = "eof\\", .expected = "eof\\" },
        .{ .input = "| prior\\\n| eof\\", .expected = "| prior\n| eof\\" },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "setext lookahead holds a candidate line until its underline, successor, or rule decides it" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8, rule_calls: usize }{
        .{ .input = "Title\nnext words here", .expected = "Title\nnext words ", .rule_calls = 0 },
        .{ .input = "Setext\\\n---\n", .expected = test_theme.system_notice_text_style ++ "\x1b[1mSetext\x1b[22m" ++ test_fg_close ++ "\n", .rule_calls = 0 },
        .{ .input = "\\*\\*literal bold\\*\\*\n---\n", .expected = test_theme.system_notice_text_style ++ "\x1b[1m**literal bold**\x1b[22m" ++ test_fg_close ++ "\n", .rule_calls = 0 },
        .{
            .input = "# ATX heading\n---\n- list item\n---\n> quoted text\n---\nordinary prose\n___\n",
            .expected = test_theme.hint_style ++ "\x1b[1mATX heading\x1b[22m" ++ test_fg_close ++ "\n" ++
                "\x1b[2m• \x1b[22mlist item\n" ++
                test_rail ++ "quoted text\n" ++
                "ordinary prose\n",
            .rule_calls = 4,
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, case.input, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings(case.expected, out.items);
        try std.testing.expectEqual(case.rule_calls, capture.calls);
    }
}

test "emphasis delimiters pair by flanking and the delimiter stack and leave unpaired markers literal" {
    const alloc = std.testing.allocator;
    // An em dash, curly quotes, and a fullwidth comma are punctuation, so the
    // marker beside them opens or closes; CJK letters are word characters,
    // so a star still delimits between them while an underscore does not.
    // Letters outside ASCII such as the micro sign are still letters, so an
    // underscore between them stays intraword.
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "paragraph _italic_ and __bold__ with snake_case, snake__case, _ spaced_, and __ spaced__.\n",
            .expected = "paragraph \x1b[3mitalic\x1b[23m and \x1b[1mbold\x1b[22m with snake_case, snake__case, _ spaced_, and __ spaced__.\n",
        },
        .{
            .input = "_unclosed\n__unclosed\n`_literal_ __literal__`\n",
            .expected = "_unclosed\n" ++
                "__unclosed\n" ++
                test_theme.inline_code_open ++ "_literal_ __literal__" ++ test_fg_close ++ "\n",
        },
        .{
            .input = "*not a list item\n" ++
                "**bold** then **open\n" ++
                "~~gone~~ and ~~stays\n" ++
                "a ` b **bold**\n" ++
                "**bold with `code` inside** *it*\n" ++
                "***both*** and **`code`**\n" ++
                "See *italic** plain\n" ++
                "text **** here **bold** and ~~~~ then ~~gone~~ and *** end\n" ++
                "**a __b__ c** and *x _y_ z*\n" ++
                "foo*bar*baz and snake_case_name and 3 * 5 = 15\n",
            .expected = "*not a list item\n" ++
                "\x1b[1mbold\x1b[22m then **open\n" ++
                "\x1b[9mgone\x1b[29m and ~~stays\n" ++
                "a ` b \x1b[1mbold\x1b[22m\n" ++
                "\x1b[1mbold with " ++ test_theme.inline_code_open ++ "code" ++ test_fg_close ++ " inside\x1b[22m \x1b[3mit\x1b[23m\n" ++
                "\x1b[3m\x1b[1mboth\x1b[22m\x1b[23m and \x1b[1m" ++ test_theme.inline_code_open ++ "code" ++ test_fg_close ++ "\x1b[22m\n" ++
                "See \x1b[3mitalic\x1b[23m* plain\n" ++
                "text **** here \x1b[1mbold\x1b[22m and ~~~~ then \x1b[9mgone\x1b[29m and *** end\n" ++
                "\x1b[1ma \x1b[1mb\x1b[22m\x1b[1m c\x1b[22m and \x1b[3mx \x1b[3my\x1b[23m\x1b[3m z\x1b[23m\n" ++
                "foo\x1b[3mbar\x1b[23mbaz and snake_case_name and 3 * 5 = 15\n",
        },
        .{
            .input = "a\xc2\xb5_b_ and x\xc2\xaa_y_ and \xe3\x80\xb1_z_\n",
            .expected = "a\xc2\xb5_b_ and x\xc2\xaa_y_ and \xe3\x80\xb1_z_\n",
        },
        .{
            .input = "a\xe2\x80\x94_b_ \xe2\x80\x9c*q*\xe2\x80\x9d \xe4\xb8\xad*\xe5\xbc\xb7*\xe8\xaa\xbf \xe4\xb8\xad_\xe5\xbc\xb7_\xe8\xaa\xbf **x**\xef\xbc\x8c\n",
            .expected = "a\xe2\x80\x94\x1b[3mb\x1b[23m \xe2\x80\x9c\x1b[3mq\x1b[23m\xe2\x80\x9d \xe4\xb8\xad\x1b[3m\xe5\xbc\xb7\x1b[23m\xe8\xaa\xbf \xe4\xb8\xad_\xe5\xbc\xb7_\xe8\xaa\xbf \x1b[1mx\x1b[22m\xef\xbc\x8c\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "underscore formatted URLs require exact active markers" {
    const alloc = std.testing.allocator;
    const no_link_inputs = [_][]const u8{
        "snake_https://example.com\n",
        "snake__https://example.com\n",
        "_prefix__https://example.com\n",
        "__prefix__https://example.com\n",
    };

    for (no_link_inputs) |input| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, input, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b]8;") == null);
    }

    // Trailing underscores are outside the URL, as in GFM autolinks, so the
    // mismatched runs pair on their shared length and the extra underscore
    // stays literal next to the styled link.
    const mismatched_run_cases = [_]struct {
        input: []const u8,
        url: []const u8,
        prefix: []const u8,
        tail: []const u8,
    }{
        .{ .input = "_https://example.com/path__ tail\n", .url = ";https://example.com/path\x1b\\", .prefix = "\x1b[3m\x1b]8;", .tail = "\x1b[23m_ tail\n" },
        .{ .input = "__https://example.com/path_ tail\n", .url = ";https://example.com/path\x1b\\", .prefix = "_\x1b[3m\x1b]8;", .tail = "\x1b[23m tail\n" },
    };

    for (mismatched_run_cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.items, case.url) != null);
        try std.testing.expect(std.mem.startsWith(u8, out.items, case.prefix));
        try std.testing.expect(std.mem.endsWith(u8, out.items, case.tail));
    }
}

test "ATX headings strip closing hashes, expose escapes, and style inline content" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "#notATag\n", .expected = "#notATag\n" },
        .{
            .input = "## Title ##\n   ## Indented\n## Keep#\n## Trail ##   \n    ## code\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1mTitle\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_theme.system_notice_text_style ++ "\x1b[1mIndented\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_theme.system_notice_text_style ++ "\x1b[1mKeep#\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_theme.system_notice_text_style ++ "\x1b[1mTrail\x1b[22m" ++ test_fg_close ++ "\n" ++
                "    ## code\n",
        },
        .{
            .input = "## C:\\ ###\n## trailing\\\n> ## C:\\ ###\n> ## quoted\\\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1mC:\\\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_theme.system_notice_text_style ++ "\x1b[1mtrailing\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_rail ++ test_theme.system_notice_text_style ++ "\x1b[1mC:\\\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_rail ++ test_theme.system_notice_text_style ++ "\x1b[1mquoted\x1b[22m" ++ test_fg_close ++ "\n",
        },
        .{
            .input = "## \\*\\*literal bold\\*\\* and `\\*code\\*`\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1m**literal bold** and " ++ test_theme.inline_code_open ++ "\\*code\\*" ++ test_fg_close ++ "\x1b[22m" ++ test_fg_close ++ "\n",
        },
        .{
            .input = "## __Strong__ snake__case __ spaced__\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1mStrong snake__case __ spaced__\x1b[22m" ++ test_fg_close ++ "\n",
        },
        .{
            .input = "## 2 ** 8 and **strong** and __also__\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1m2 ** 8 and strong and also\x1b[22m" ++ test_fg_close ++ "\n",
        },
        .{
            .input = "## Run ``**raw**`` now\n",
            .expected = test_theme.system_notice_text_style ++ "\x1b[1mRun " ++ test_theme.inline_code_open ++ "**raw**" ++ test_fg_close ++ " now\x1b[22m" ++ test_fg_close ++ "\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "code spans match backtick runs and entities decode only in prose within bounds" {
    const alloc = std.testing.allocator;
    // A semicolon farther than the longest accepted name never forms an entity.
    var ampersands: std.ArrayList(u8) = .empty;
    defer ampersands.deinit(alloc);
    try ampersands.appendNTimes(alloc, '&', 1024);
    try ampersands.append(alloc, '\n');

    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "use `` a ` b `` and ``x`` here\n",
            .expected = "use " ++ test_theme.inline_code_open ++ "a ` b" ++ test_fg_close ++ " and " ++ test_theme.inline_code_open ++ "x" ++ test_fg_close ++ " here\n",
        },
        .{
            .input = "`a``b` and ``` lonely **bold**\n",
            .expected = test_theme.inline_code_open ++ "a``b" ++ test_fg_close ++ " and ``` lonely \x1b[1mbold\x1b[22m\n",
        },
        .{
            .input = "x&#27;[2Ky &#x1b;[31m &#7; &#127;&#x9b; &#0; &#x41;\n",
            .expected = "x&#27;[2Ky &#x1b;[31m &#7; &#127;&#x9b; \xef\xbf\xbd A\n",
        },
        .{ .input = "&ampersand; &amp;\n", .expected = "&ampersand; &\n" },
        .{ .input = ampersands.items, .expected = ampersands.items },
        .{
            .input = "a &amp; b &lt;c&gt; &quot;d&quot; &#39;e&#39; &#x2192; `&amp;` &unknown; &amp\n",
            .expected = "a & b <c> \"d\" 'e' → " ++ test_theme.inline_code_open ++ "&amp;" ++ test_fg_close ++ " &unknown; &amp\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "setext headings use ATX styles and bypass thematic rules, flush at EOF, and discard on reset" {
    const alloc = std.testing.allocator;
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, "Workspace *overview*\n", &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqual(@as(usize, 0), out.items.len);

        try processor.pushWithCompletions(
            alloc,
            "===\nInstallation **guide**\n---\n",
            &out,
            .{ .thematic_rule = &completion },
        );
        try std.testing.expectEqualStrings(
            test_theme.hint_style ++ "\x1b[1mWorkspace \x1b[3moverview\x1b[23m\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_theme.system_notice_text_style ++ "\x1b[1mInstallation guide\x1b[22m" ++ test_fg_close ++ "\n",
            out.items,
        );
        try std.testing.expectEqual(@as(usize, 0), capture.calls);

        try processor.pushWithCompletions(alloc, "\n---\n", &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqual(@as(usize, 1), capture.calls);
    }
    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, "ordinary title\n", &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings("ordinary title\n", out.items);

        out.clearRetainingCapacity();
        try processor.pushWithCompletions(alloc, "discarded title\n", &out, .{ .thematic_rule = &completion });
        processor.reset(alloc);
        try processor.pushWithCompletions(alloc, "---\n", &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqual(@as(usize, 1), capture.calls);
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
}

test "definition markers cannot cross code or table boundaries" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, preceding: []const u8 }{
        .{
            .input = "Status\n: accepted\n```\ncode\n```\n: stale\n",
            .preceding = "\x1b[2m  \x1b[22maccepted\n",
        },
        .{
            .input = "Status\n: accepted\n| Name |\n| --- |\n| value |\n: stale\n",
            .preceding = "\x1b[2m  \x1b[22maccepted\n",
        },
        .{
            .input = "Status\n```\ncode\n```\n: stale\n",
            .preceding = "Status\n",
        },
        .{
            .input = "Status\n| Name |\n| --- |\n| value |\n: stale\n",
            .preceding = "Status\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, case.input, &out, .{ .thematic_rule = &completion });
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expect(std.mem.indexOf(u8, out.items, case.preceding) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "\n: stale\n") != null);
    }
}

test "definition lines need a preceding term, a separator, and adjacency and keep hard-break markers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8, with_rule: bool = true }{
        .{ .input = ": orphan\n: second marker\n", .expected = ": orphan\n: second marker\n" },
        .{
            .input = "Status\n:no-space\nEmpty\n: \t\nSeparated\n\n: body\n",
            .expected = "Status\n:no-space\nEmpty\n: \t\nSeparated\n\n: body\n",
        },
        .{ .input = "Direct\n: body\n", .expected = "Direct\n: body\n", .with_rule = false },
        .{
            .input = "Status\n: line\\\n: eof\\",
            .expected = "Status\n" ++
                "\x1b[2m  \x1b[22mline\n" ++
                "\x1b[2m  \x1b[22meof\\",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();
        const completions: MarkdownCompletions = if (case.with_rule) .{ .thematic_rule = &completion } else .{};

        try processor.pushWithCompletions(alloc, case.input, &out, completions);
        try processor.flushWithCompletions(alloc, &out, completions);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

fn checkSetextLookaheadAllocationFailures(alloc: Allocator) !void {
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = RuleCapture{};
    var completion = capture.completion();

    try processor.pushWithCompletions(alloc, "allocation title\n---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqualStrings(test_theme.system_notice_text_style ++ "\x1b[1mallocation title\x1b[22m" ++ test_fg_close ++ "\n", out.items);
}

fn checkDefinitionListAllocationFailures(alloc: Allocator) !void {
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = RuleCapture{};
    var completion = capture.completion();

    try processor.pushWithCompletions(
        alloc,
        "Status\n: **Running**\n: second definition\n",
        &out,
        .{ .thematic_rule = &completion },
    );
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqualStrings(
        "Status\n" ++
            "\x1b[2m  \x1b[22m\x1b[1mRunning\x1b[22m\n" ++
            "\x1b[2m  \x1b[22msecond definition\n",
        out.items,
    );
}

test "table cell footnote references project deferred definitions" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^state] |\n" ++
            "[^state]: The state comes from the deployment record.\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.indexOf(u8, out.items, "[^state]") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2m[1] \x1b[22m") != null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        out.items,
        "\n\n\x1b[2m[1] \x1b[22mThe state comes from the deployment record.\n",
    ));
}

test "footnotes number by first reference, keep the first definition, and format multiline bodies" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "The cache is scoped to this request.[^cache]\n\n" ++
                "[^cache]: It is discarded after the request completes.\n",
            .expected = "The cache is scoped to this request.\x1b[2m[1]\x1b[22m\n\n" ++
                "\x1b[2m[1] \x1b[22mIt is discarded after the request completes.\n",
        },
        .{
            .input = "[^second]: The second definition arrives first.\n" ++
                "[^first]: The first definition arrives second.\n" ++
                "First[^first], second[^second], and first again[^first].\n" ++
                "[^first]: This duplicate definition is ignored.\n",
            .expected = "First\x1b[2m[1]\x1b[22m, second\x1b[2m[2]\x1b[22m, and first again\x1b[2m[1]\x1b[22m.\n\n" ++
                "\x1b[2m[1] \x1b[22mThe first definition arrives second.\n" ++
                "\x1b[2m[2] \x1b[22mThe second definition arrives first.\n",
        },
        .{
            .input = "[^cache]: First **formatted** line.\n" ++
                "  Second continuation line.\n" ++
                "\tThird continuation line.\n" ++
                "The cache is scoped to this request.[^cache]",
            .expected = "The cache is scoped to this request.\x1b[2m[1]\x1b[22m\n\n" ++
                "\x1b[2m[1] \x1b[22mFirst \x1b[1mformatted\x1b[22m line.\n" ++
                "\x1b[2m    \x1b[22mSecond continuation line.\n" ++
                "\x1b[2m    \x1b[22mThird continuation line.\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "escaped malformed and code footnote candidates remain literal" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "\\[^escaped] \x60[^code]\x60 [^] [^missing]:\n\n" ++
            "    [^block]: literal code\n",
        &out,
    );
    try processor.flush(alloc, &out);

    try std.testing.expect(std.mem.indexOf(u8, out.items, "[1]") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[^escaped]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[^code]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[^missing]:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[^block]: literal code") != null);
}

fn checkFootnoteAllocationFailures(alloc: Allocator) !void {
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(
        alloc,
        "The cache is scoped to this request.[^cache]\n" ++
            "[^cache]: First **formatted** line.\n" ++
            "  Second continuation line.\n",
        &out,
    );
    try processor.flush(alloc, &out);
}

test "markdown setext lookahead, definition lists, footnotes, and code block clones free every allocation failure" {
    const checks = .{
        checkSetextLookaheadAllocationFailures,
        checkDefinitionListAllocationFailures,
        checkFootnoteAllocationFailures,
    };
    inline for (checks) |check| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, check, .{});
    }

    const alloc = std.testing.allocator;
    var source = CodeBlockPayload{
        .language = try alloc.dupe(u8, "zig"),
        .code = try alloc.dupe(u8, "const value = 1;\n"),
    };
    defer source.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, source.clone(failing.allocator()));
}

test "list and task list markers render only inside their bounded grammar" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "\xe2\x80\xa2 third item\n  \xe2\x80\xa2 nested\n",
            .expected = "\x1b[2m\xe2\x80\xa2 \x1b[22mthird item\n  \x1b[2m\xe2\x80\xa2 \x1b[22mnested\n",
        },
        .{
            .input = "+ plus item\n-\ttabbed item\n+not a list\n",
            .expected = "\x1b[2m\xe2\x80\xa2 \x1b[22mplus item\n\x1b[2m\xe2\x80\xa2 \x1b[22mtabbed item\n+not a list\n",
        },
        .{ .input = "\xe2\x80\xa2item\n\xe2\x80\xa2\n", .expected = "\xe2\x80\xa2item\n\xe2\x80\xa2\n" },
        .{
            .input = "1) first\n12) twelfth\n1234567890. too long\n",
            .expected = "\x1b[2m1)\x1b[22m first\n" ++
                "\x1b[2m12)\x1b[22m twelfth\n" ++
                "1234567890. too long\n",
        },
        .{
            .input = "- [ ] pending **task**\n" ++
                "- [x] done\n" ++
                "  * [X] nested done\n" ++
                "- [ ]\n",
            .expected = "\x1b[2m\xe2\x98\x90 \x1b[22mpending \x1b[1mtask\x1b[22m\n" ++
                test_task_done ++ " done\n" ++
                "  " ++ test_task_done ++ " nested done\n" ++
                "\x1b[2m\xe2\x98\x90\x1b[22m\n",
        },
        .{
            .input = "1. [ ] first\n2. [X] done\n",
            .expected = "\x1b[2m1.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22mfirst\n" ++
                "\x1b[2m2.\x1b[22m " ++ test_task_done ++ " done\n",
        },
        .{
            .input = "- [x]done\n" ++
                "- [-] unsupported\n" ++
                "- [ ]pending\n" ++
                "ordinary [x] prose\n" ++
                "```text\n" ++
                "- [x] literal code\n" ++
                "```\n",
            .expected = "\x1b[2m\xe2\x80\xa2 \x1b[22m[x]done\n" ++
                "\x1b[2m\xe2\x80\xa2 \x1b[22m[-] unsupported\n" ++
                "\x1b[2m\xe2\x80\xa2 \x1b[22m[ ]pending\n" ++
                "ordinary [x] prose\n" ++
                test_rail ++ "- [x] literal code\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "fenced and indented code render with a gutter and drop list item indentation" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "````md\n```zig\ninner\n```\n````\nafter\n",
            .expected = test_rail ++ "```zig\n" ++
                test_rail ++ "inner\n" ++
                test_rail ++ "```\n" ++
                "after\n",
        },
        .{
            .input = "~~~zig\nconst value = **1**;\n```\n~~~\n",
            .expected = test_rail ++ "const value = **1**;\n" ++
                test_rail ++ "```\n",
        },
        .{
            .input = "1. step\n   ```sh\n   ls -la\n     nested\n   ```\n- next\n",
            .expected = "\x1b[2m1.\x1b[22m step\n" ++
                test_rail ++ "ls -la\n" ++
                test_rail ++ "  nested\n" ++
                "\x1b[2m\xe2\x80\xa2 \x1b[22mnext\n",
        },
        .{
            .input = "1. item\n\t```\n\tcode\n\t```\n\tprose after\n",
            .expected = "\x1b[2m1.\x1b[22m item\n" ++
                test_rail ++ "code\n" ++
                "\tprose after\n",
        },
        // Known cost of the plus rule: a loose nested list written as "- a", a
        // blank line, then "    + nested" renders the nested line as indented
        // code, while "-" or "*" at the same indent still become list items.
        .{
            .input = "    + value\n    second\ntext\n- a\n    + nested\n",
            .expected = test_rail ++ "+ value\n" ++
                test_rail ++ "second\n" ++
                "text\n" ++
                "\x1b[2m\xe2\x80\xa2 \x1b[22ma\n" ++
                "    \x1b[2m\xe2\x80\xa2 \x1b[22mnested\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "code fence helpers skip the whole marker run and close only on a matching bare run" {
    try std.testing.expectEqualStrings("md", bp.codeFenceLanguage("````md"));
    try std.testing.expectEqualStrings("zig", bp.codeFenceLanguage("```   zig extra"));
    try std.testing.expectEqualStrings("", bp.codeFenceLanguage("~~~"));

    const open = bp.CodeFence{ .marker = '`', .run = 4, .indent = 0 };
    try std.testing.expect(bp.closesCodeFence("````", open));
    try std.testing.expect(bp.closesCodeFence("`````  ", open));
    try std.testing.expect(!bp.closesCodeFence("```", open));
    try std.testing.expect(!bp.closesCodeFence("~~~~", open));
    try std.testing.expect(!bp.closesCodeFence("```` trailing", open));
}

test "blockquotes render inner headings, lists, lazy continuations, and nested markers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "> ## Note\n> - one\n> 2. two\n> - [x] done\n> plain\n",
            .expected = test_rail ++ test_theme.system_notice_text_style ++ "\x1b[1mNote\x1b[22m" ++ test_fg_close ++ "\n" ++
                test_rail ++ "\x1b[2m• \x1b[22mone\n" ++
                test_rail ++ "\x1b[2m2.\x1b[22m two\n" ++
                test_rail ++ test_task_done ++ " done\n" ++
                test_rail ++ "plain\n",
        },
        .{
            .input = "> > first **quoted** line\n" ++
                "lazy second line\n> > explicit third line\nlazy fourth line\n\noutside\n",
            .expected = test_rail ++ test_rail ++ "first \x1b[1mquoted\x1b[22m line\n" ++
                test_rail ++ test_rail ++ "lazy second line\n" ++
                test_rail ++ test_rail ++ "explicit third line\n" ++
                test_rail ++ test_rail ++ "lazy fourth line\n\n" ++
                "outside\n",
        },
        .{
            .input = "  > > **deep** note\n" ++
                "> > > third depth\n" ++
                "> >\n" ++
                ">> compact\n" ++
                "> >not\n",
            .expected = "  " ++ test_rail ++ test_rail ++ "\x1b[1mdeep\x1b[22m note\n" ++
                test_rail ++ test_rail ++ test_rail ++ "third depth\n" ++
                test_rail ++ test_rail ++ "\n" ++
                ">> compact\n" ++
                test_rail ++ ">not\n",
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "lazy blockquotes stop before structural rows, headings, and fences and preserve EOF backslashes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8, rule_calls: usize }{
        .{
            .input = "> quote\nlazy continuation\n===\n---\noutside\n> quote again\n- list item\n> quote at EOF\nlazy EOF\\",
            .expected = test_rail ++ "quote\n" ++
                test_rail ++ "lazy continuation\n" ++
                test_rail ++ "===\n" ++
                "outside\n" ++
                test_rail ++ "quote again\n" ++
                "\x1b[2m\xe2\x80\xa2 \x1b[22mlist item\n" ++
                test_rail ++ "quote at EOF\n" ++
                test_rail ++ "lazy EOF\\",
            .rule_calls = 1,
        },
        .{
            .input = "> quote before heading\n# heading\nheading outside\n> quote before fence\n```zig\ncode\n```\nafter fence\n",
            .expected = test_rail ++ "quote before heading\n" ++
                test_theme.hint_style ++ "\x1b[1mheading\x1b[22m" ++ test_fg_close ++ "\n" ++
                "heading outside\n" ++
                test_rail ++ "quote before fence\n" ++
                test_rail ++ "code\n" ++
                "after fence\n",
            .rule_calls = 0,
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, case.input, &out, .{ .thematic_rule = &completion });
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings(case.expected, out.items);
        try std.testing.expectEqual(case.rule_calls, capture.calls);
    }
}

test "reset and flush end definition, lazy blockquote, and indented code continuation" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { reset: bool, next: []const u8, expected: []const u8 }{
        .{ .reset = true, .next = "next turn\n", .expected = test_rail ++ "quote\nnext turn\n" },
        .{ .reset = false, .next = "next stream\n", .expected = test_rail ++ "quote\nnext stream\n" },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, "> quote\n", &out);
        if (case.reset) processor.reset(alloc) else try processor.flush(alloc, &out);
        try processor.push(alloc, case.next, &out);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = RuleCapture{};
        var completion = capture.completion();

        try processor.pushWithCompletions(alloc, "Status\n: accepted\n", &out, .{ .thematic_rule = &completion });
        processor.reset(alloc);
        out.clearRetainingCapacity();
        try processor.pushWithCompletions(alloc, ": stale\n", &out, .{ .thematic_rule = &completion });
        try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
        try std.testing.expectEqualStrings(": stale\n", out.items);
    }

    {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, "    stale code\n", &out);
        processor.reset(alloc);
        try processor.push(alloc, "after reset\n", &out);
        try std.testing.expectEqualStrings(test_rail ++ "stale code\nafter reset\n", out.items);
    }
}

test "code block completions capture language and literal source for fenced and indented blocks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        chunks: []const []const u8,
        flush: bool = false,
        out: []const u8 = "",
        language: []const u8,
        code: []const u8,
    }{
        .{
            .chunks = &.{"Before block.\n~~~  Zig example\n  const value = **1**;\n```\n~~~\nAfter block.\n"},
            .out = "Before block.\nAfter block.\n",
            .language = "Zig",
            .code = "  const value = **1**;\n```\n",
        },
        .{
            .chunks = &.{ "Before block.\r\n```  Zig example\r", "\n  const value = **1**;\r\n```\r\nAfter block.\r\n" },
            .out = "Before block.\nAfter block.\n",
            .language = "Zig",
            .code = "  const value = **1**;\n",
        },
        .{
            .chunks = &.{"\n    | literal | pipe |\n    ```zig\n    const value = **1**;\n        nested\nplain text\n"},
            .out = "\nplain text\n",
            .language = "",
            .code = "| literal | pipe |\n```zig\nconst value = **1**;\n    nested\n",
        },
        .{ .chunks = &.{"\t  tail"}, .flush = true, .language = "", .code = "  tail\n" },
        .{ .chunks = &.{"```text\nlast line"}, .flush = true, .language = "text", .code = "last line\n" },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        var capture = CodeCapture{};
        defer capture.deinit();
        var completion = capture.completion();

        for (case.chunks) |chunk| {
            try processor.pushWithCompletions(alloc, chunk, &out, .{ .code = &completion });
        }
        if (case.flush) try processor.flushWithCompletions(alloc, &out, .{ .code = &completion });

        const block = capture.block orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.language, block.language);
        try std.testing.expectEqualStrings(case.code, block.code);
        try std.testing.expectEqualStrings(case.out, out.items);
    }
}

test "indented code requires a blank boundary and yields to list and lazy quote content" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = CodeCapture{};
    defer capture.deinit();
    var completion = capture.completion();

    try processor.pushWithCompletions(
        alloc,
        "paragraph\n    continuation\n\n   three spaces\n\n    - list item\n> quote\n    lazy continuation\n\nafter quote\n",
        &out,
        .{ .code = &completion },
    );

    try std.testing.expect(capture.block == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "    continuation") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "   three spaces") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, test_rail ++ "    lazy continuation") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, test_rail ++ "- list item") == null);
}

test "line intake buffers partial lines across chunks, completes streamed bare URLs, and preserves standalone carriage returns" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try processor.push(alloc, ">", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try processor.push(alloc, "\n", &out);
    try std.testing.expectEqualStrings(test_rail ++ "\n", out.items);

    out.clearRetainingCapacity();
    try processor.push(alloc, "**bol", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try processor.push(alloc, "d** rest\n", &out);
    try std.testing.expectEqualStrings("\x1b[1mbold\x1b[22m rest\n", out.items);

    out.clearRetainingCapacity();
    try processor.push(alloc, "run `zig", &out);
    try std.testing.expectEqualStrings("run ", out.items);
    try processor.push(alloc, " build` now\n", &out);
    try std.testing.expectEqualStrings("run " ++ test_theme.inline_code_open ++ "zig build" ++ test_fg_close ++ " now\n", out.items);

    out.clearRetainingCapacity();
    try processor.push(alloc, "left\rright\n", &out);
    try std.testing.expectEqualStrings("left\rright\n", out.items);

    out.clearRetainingCapacity();
    const id_before = link_id_counter;
    try processor.push(alloc, "visit https", &out);
    try std.testing.expectEqualStrings("visit ", out.items);
    try processor.push(alloc, "://example.com/docs\n", &out);
    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        "visit \x1b]8;id=reirin-{d};https://example.com/docs\x1b\\" ++ test_link_open ++ "https://example.com/docs" ++ test_link_close ++ "\n",
        .{id_before},
    );
    try std.testing.expectEqualStrings(expected, out.items);
}

test "flush preserves unmatched emphasis and code openers" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "oops **never closed", "run `zig build" }) |input| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, input, &out);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings(input, out.items);
    }
}

test "emphasis lookahead agrees with links, code spans, and bare URLs" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    // A backtick inside link text is not a code opener and a star inside a
    // code span is not a closer.
    try processor.push(alloc, "[use `](https://example.com) **bold** `code`\n[use `](https://example.com) *open `code*`\n", &out);
    try std.testing.expect(std.mem.endsWith(u8, tu.nthLine(out.items, 0).?, " \x1b[1mbold\x1b[22m " ++ test_theme.inline_code_open ++ "code" ++ test_fg_close));
    try std.testing.expect(std.mem.endsWith(u8, tu.nthLine(out.items, 1).?, " *open " ++ test_theme.inline_code_open ++ "code*" ++ test_fg_close));

    // Emphasis around a multi backtick code span still pairs.
    out.clearRetainingCapacity();
    try processor.push(alloc, "See _a ``b`c`` d_ end\n", &out);
    try std.testing.expectEqualStrings("See \x1b[3ma " ++ test_theme.inline_code_open ++ "b`c" ++ test_fg_close ++ " d\x1b[23m end\n", out.items);

    // URL punctuation is never read as markup, and a delimiter that ends a
    // URL still closes the span around it.
    out.clearRetainingCapacity();
    try processor.push(alloc, "https://example.com/`x*y` **bold** `code`\n", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";https://example.com/`x*y`\x1b\\") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, " \x1b[1mbold\x1b[22m " ++ test_theme.inline_code_open ++ "code" ++ test_fg_close ++ "\n"));
    // A trailing delimiter is trimmed from the URL and closes the span.
    out.clearRetainingCapacity();
    try processor.push(alloc, "*see https://example.com/a* and `code`\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[3msee \x1b]8;id=reirin-"));
    try std.testing.expect(std.mem.endsWith(
        u8,
        out.items,
        ";https://example.com/a\x1b\\" ++ test_link_open ++ "https://example.com/a" ++ test_link_close ++ "\x1b[23m and " ++ test_theme.inline_code_open ++ "code" ++ test_fg_close ++ "\n",
    ));
    // Like a GFM autolink, a URL extends to the next whitespace regardless of
    // active styles, so interior punctuation belongs to the URL and the rest
    // of the line is read after it.
    out.clearRetainingCapacity();
    try processor.push(alloc, "*https://example.com/a*`some code` **bold** `x`\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "*\x1b]8;"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";https://example.com/a*`some\x1b\\") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, " code" ++ test_theme.inline_code_open ++ "**bold**" ++ test_fg_close ++ "x`\n"));
    out.clearRetainingCapacity();
    try processor.push(alloc, "text **** https://example.com\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "text **** \x1b]8;"));
}

test "repeated delimiters preserve literals links and nested style boundaries" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);

    // Keep every adversarial shape, but bound the fixture rather than timing
    // the host clock. The fast-tier runner owns the execution-time budget.
    const repeats = 256;
    const shapes = [_]struct { prefix: []const u8 = "", unit: []const u8, suffix: []const u8 = "\n", expected: ?[]const u8 = null }{
        .{ .unit = "*a _b ~~c " },
        .{ .unit = "a* b_ c~~ " },
        .{ .prefix = "text ", .unit = "*", .suffix = "x\n" },
        .{ .unit = "[" },
        .{ .unit = "![" },
        .{ .unit = "[", .suffix = "]\n" },
        .{ .unit = "![", .suffix = "]\n" },
        .{ .unit = "[^", .suffix = "]\n", .expected = "\x1b[2m[1]\x1b[22m\n" },
    };
    for (shapes) |shape| {
        out.clearRetainingCapacity();
        line.clearRetainingCapacity();
        try line.appendSlice(alloc, shape.prefix);
        for (0..repeats) |_| try line.appendSlice(alloc, shape.unit);
        try line.appendSlice(alloc, shape.suffix);
        try processor.push(alloc, line.items, &out);
        try std.testing.expectEqualStrings(shape.expected orelse line.items, out.items);
    }

    // A long closer consumes one marker, leaving the rest literal.
    out.clearRetainingCapacity();
    line.clearRetainingCapacity();
    try line.appendSlice(alloc, "*a");
    try line.appendNTimes(alloc, '*', 1024);
    try line.appendSlice(alloc, "x\n");
    try expected.appendSlice(alloc, "\x1b[3ma\x1b[23m");
    try expected.appendNTimes(alloc, '*', 1023);
    try expected.appendSlice(alloc, "x\n");
    try processor.push(alloc, line.items, &out);
    try std.testing.expectEqualStrings(expected.items, out.items);

    const url_shapes = [_]struct { unit: []const u8, tail: []const u8, repeat: usize }{
        .{ .unit = "*a https://example.com/b _c ~~d ", .tail = " _c ~~d ", .repeat = repeats },
        .{ .unit = "https://example.com ", .tail = " ", .repeat = 1 },
    };
    for (url_shapes) |shape| {
        out.clearRetainingCapacity();
        line.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        const id_before = link_id_counter;
        const url = if (shape.repeat == 1) "https://example.com" else "https://example.com/b";
        for (0..shape.repeat) |index| {
            try line.appendSlice(alloc, shape.unit);
            if (shape.repeat != 1) try expected.appendSlice(alloc, "*a ");
            var link_buf: [256]u8 = undefined;
            const link = try std.fmt.bufPrint(
                &link_buf,
                "\x1b]8;id=reirin-{d};{s}\x1b\\" ++ test_link_open ++ "{s}" ++ test_link_close ++ "{s}",
                .{ id_before +% @as(u32, @intCast(index)), url, url, shape.tail },
            );
            try expected.appendSlice(alloc, link);
        }
        if (shape.repeat == 1) {
            try line.appendNTimes(alloc, '*', 1024);
            try expected.appendNTimes(alloc, '*', 1024);
        }
        try line.append(alloc, '\n');
        try expected.append(alloc, '\n');
        try processor.push(alloc, line.items, &out);
        try std.testing.expectEqualStrings(expected.items, out.items);
    }

    // Deep successful pairs restore outer italic until the final closer.
    out.clearRetainingCapacity();
    line.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    for (0..repeats) |_| {
        try line.appendSlice(alloc, "*a ");
        try expected.appendSlice(alloc, "\x1b[3ma ");
    }
    for (0..repeats) |index| {
        try line.appendSlice(alloc, "b* ");
        try expected.appendSlice(alloc, "b\x1b[23m");
        if (index + 1 < repeats) try expected.appendSlice(alloc, "\x1b[3m");
        try expected.append(alloc, ' ');
    }
    try line.append(alloc, '\n');
    try expected.append(alloc, '\n');
    try processor.push(alloc, line.items, &out);
    try std.testing.expectEqualStrings(expected.items, out.items);

    // A partially matched closer leaves its failed remainder literal even
    // with many incompatible openers behind it.
    out.clearRetainingCapacity();
    line.clearRetainingCapacity();
    expected.clearRetainingCapacity();
    for (0..repeats) |_| {
        try line.appendSlice(alloc, "*a ");
        try expected.appendSlice(alloc, "*a ");
    }
    for (0..repeats) |_| {
        try line.appendSlice(alloc, "_b c__ ");
        try expected.appendSlice(alloc, "\x1b[3mb c\x1b[23m_ ");
    }
    try line.append(alloc, '\n');
    try expected.append(alloc, '\n');
    try processor.push(alloc, line.items, &out);
    try std.testing.expectEqualStrings(expected.items, out.items);
}

test "borderless pipe tables align styled cells by their visible width" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const input =
        "| Aspect | Value |\n" ++
        "|--------|-------|\n" ++
        "| **bold** | x |\n" ++
        "| plain    | y |\n";
    try processor.push(alloc, input, &out);
    try processor.flush(alloc, &out);

    const expected =
        "\x1b[1mAspect\x1b[22m  \x1b[1mValue\x1b[22m\n" ++
        test_theme.divider_style ++ "──────  ─────" ++ test_fg_close ++ "\n" ++
        "\x1b[1mbold\x1b[22m    x\n" ++
        "plain   y\n";
    try std.testing.expectEqualStrings(expected, out.items);
}

test "pipe lines without table separators remain prose" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, buffered: bool }{
        .{ .input = "| just one |\n| stray pipes |\n", .buffered = true },
        .{ .input = "Use cmd | grep foo to filter.\nThen review the output.\n", .buffered = false },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try std.testing.expectEqualStrings(if (case.buffered) "" else case.input, out.items);
        try processor.flush(alloc, &out);
        try std.testing.expectEqualStrings(case.input, out.items);
        try std.testing.expect(std.mem.indexOf(u8, out.items, "\xe2\x94\x82") == null);
    }
}

test "pipe tables use a header rule without vertical borders and preserve alignment and code literals" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        input: []const u8,
        contains: []const []const u8,
        lacks: []const []const u8 = &.{},
    }{
        .{
            .input = "| Header |\n|--------|\n| data   |\n",
            .contains = &.{"──────"},
            .lacks = &.{ "│", "┼" },
        },
        .{
            .input = "Name | Age\n-----|-----\nAna  | 30\nBob  | 7\n",
            .contains = &.{ "────  ───", "\x1b[1mName\x1b[22m  \x1b[1mAge\x1b[22m", "Ana   30\n" },
            .lacks = &.{ "│", "┼" },
        },
        .{
            .input = "Característica | Vercel | Cloudflare\n-------------- | ------ | ----------\nEnfoque principal | Frontend | Edge compute\n",
            .contains = &.{ "\x1b[1mCaracterística\x1b[22m", "Enfoque principal  Frontend  Edge compute\n" },
            .lacks = &.{ "│", "┼" },
        },
        .{
            .input = "| Name | Score |\n|:-----|------:|\n| Ana  |     5 |\n",
            .contains = &.{"Ana       5\n"},
        },
        .{
            .input = "| Name | Note |\n|------|:----:|\n| Ana  | ok   |\n",
            .contains = &.{"Ana    ok\n"},
        },
        .{
            .input = "```\n| not | a |\n|-----|---|\n| table | really |\n```\n",
            .contains = &.{ "| not | a |", "| table | really |" },
        },
    };
    for (cases) |case| {
        var processor = MarkdownProcessor{};
        defer processor.deinit(alloc);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        try processor.push(alloc, case.input, &out);
        try processor.flush(alloc, &out);
        for (case.contains) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, out.items, needle) != null);
        }
        for (case.lacks) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, out.items, needle) == null);
        }
    }
}

test "thematic rule completion handles newline and EOF without matching H6 content" {
    const alloc = std.testing.allocator;
    var processor = MarkdownProcessor{};
    defer processor.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var capture = RuleCapture{};
    var completion = capture.completion();

    try processor.pushWithCompletions(alloc, "---\n", &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try processor.pushWithCompletions(alloc, "___", &out, .{ .thematic_rule = &completion });
    try processor.flushWithCompletions(alloc, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    var h6: std.ArrayList(u8) = .empty;
    defer h6.deinit(alloc);
    try h6.appendSlice(alloc, "###### ");
    var i: usize = 0;
    while (i < horizontal_rule_width) : (i += 1) try h6.appendSlice(alloc, table_horiz);
    try h6.append(alloc, '\n');
    try processor.pushWithCompletions(alloc, h6.items, &out, .{ .thematic_rule = &completion });
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expectEqualStrings(test_theme.dim_style ++ "\x1b[3m" ++ "─" ** 24 ++ "\x1b[23m" ++ test_fg_close ++ "\n", out.items);

    // A spaced asterisk rule renders as a horizontal rule when no completion intercepts it.
    var asterisks: std.ArrayList(u8) = .empty;
    defer asterisks.deinit(alloc);
    var plain_processor = MarkdownProcessor{};
    defer plain_processor.deinit(alloc);
    try plain_processor.push(alloc, "* * *\n", &asterisks);
    try std.testing.expectEqualStrings("  " ++ test_theme.divider_style ++ "─" ** 24 ++ test_fg_close ++ "\n", asterisks.items);
}

test "pipe table payload parsing keeps escaped pipes, styled cells, alignment, and ragged rows" {
    const alloc = std.testing.allocator;
    var table = try parseTablePayload(
        alloc,
        "| Name | State | Count |\n" ++
            "|:-----|:-----:|------:|\n" ++
            "| **api** | ready | 7 | extra |\n" ++
            "| worker | |\n",
    );
    defer table.deinit(alloc);

    var escaped = try parseTablePayload(
        alloc,
        "| Command | Result |\n" ++
            "| --- | --- |\n" ++
            "| printf \\| grep | works |\n",
    );
    defer escaped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), escaped.column_count);
    try std.testing.expectEqualStrings("printf | grep", escaped.rows[1].cells[0]);
    try std.testing.expect(!isPipeLine("literal \\| pipe"));
    try std.testing.expect(isPipeLine("literal \\\\| delimiter"));

    try std.testing.expectEqual(@as(usize, 4), table.column_count);
    try std.testing.expectEqual(@as(usize, 3), table.rows.len);
    try std.testing.expectEqual(TableColumnAlign.center, table.alignments[1]);
    try std.testing.expectEqual(TableColumnAlign.right, table.alignments[2]);
    try std.testing.expectEqualStrings("\x1b[1mapi\x1b[22m", table.rows[1].cells[0]);
    try std.testing.expectEqualStrings("extra", table.rows[1].cells[3]);
    try std.testing.expectEqual(@as(usize, 2), table.rows[2].cells.len);
}
