const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const build_checkpoint = @import("build_checkpoint.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const assistant_pacer = @import("../assistant/pacer.zig");

const Allocator = std.mem.Allocator;

/// Content measure shared by transcript prose and its trailing summaries.
pub const readable_measure_cells: usize = 100;

const ProseFit = struct {
    end: usize,
    next: usize,
    has_wide_units: bool,
    recorded: bool = false,

    fn init(text: []const u8, start: usize, cells: usize) ProseFit {
        const boundary = line_break.fit(text[start..], cells);
        var has_wide_units = false;
        var index = start;
        while (index < start + boundary.end) {
            if (text[index] == 0x1b) {
                index = display_width.ansiSequenceEnd(text, index);
                continue;
            }
            const unit = display_width.displayUnitAt(text, index);
            if (unit.cell_width == 2) {
                has_wide_units = true;
                break;
            }
            index += unit.byte_len;
        }
        return .{ .end = start + boundary.end, .next = start + boundary.next, .has_wide_units = has_wide_units };
    }
};

/// A pathological combining-mark run gets a physical row boundary at this
/// byte count. The source bytes remain exact while every retained row stays
/// bounded for compact and full-view projection.
pub const literal_command_zero_width_row_byte_limit: usize = 256;

const WordBreak = struct {
    start: usize,
    end: usize,
    source_end: usize,
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    has_preceding_word: bool,
};

/// The last two space runs on the current row, kept as reflow points for
/// overflow wrapping and orphan avoidance.
const WordBreaks = struct {
    last: ?WordBreak = null,
    previous: ?WordBreak = null,

    /// Extends `last` when adjacent; otherwise demotes it to `previous`.
    fn record(self: *WordBreaks, word_break: WordBreak) void {
        if (self.last) |*last| {
            if (last.end == word_break.start) {
                last.end = word_break.end;
                last.source_end = word_break.source_end;
                return;
            }
            self.previous = last.*;
        }
        self.last = word_break;
    }
};

const Osc8Update = union(enum) {
    open: []const u8,
    close,
};

const AssistantContinuation = union(enum) {
    list_indent: usize,
    blockquote: struct {
        indent: usize,
        depth: usize,
    },
};

/// Reflow assistant prose within `cols` and the readable measure, preserving
/// SGR attributes and OSC 8 links. Shared legal boundaries fill CJK rows;
/// ASCII paragraphs retain their existing final-orphan balancing.
/// Pre-existing hard newlines in `text` are honoured. The returned slice is
/// owned by the caller and freed with `alloc`.
pub fn wrapAssistantText(alloc: Allocator, text: []const u8, cols: u16) ![]u8 {
    return wrapAssistantTextWithBaseGutter(alloc, text, cols, 0, false, false, null, null, null);
}

fn wrapAssistantTextWithBaseGutter(
    alloc: Allocator,
    text: []const u8,
    terminal_cols: u16,
    base_gutter: u16,
    replace_wide_runes_at_one_content_col: bool,
    literal_command: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    finalized_prefix_bytes: ?*usize,
    source_map: ?*RetentionSourceMap,
) ![]u8 {
    const cols: u16 = if (literal_command) terminal_cols else @intCast(@min(@as(usize, terminal_cols), @as(usize, base_gutter) + readable_measure_cells));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (finalized_prefix_bytes) |bytes| bytes.* = 0;
    var finalized_source_end: usize = 0;
    if (finalized_prefix_bytes != null) {
        if (std.mem.findScalarLast(u8, text, '\n')) |newline| {
            finalized_source_end = newline + 1;
        }
    }

    if (cols == 0) {
        return out.toOwnedSlice(alloc);
    }
    if (text.len == 0) {
        if (literal_command) {
            try appendAssistantRowStart(
                alloc,
                &out,
                base_gutter,
                .{},
                null,
                true,
            );
        }
        return out.toOwnedSlice(alloc);
    }

    if (source_map) |map| try map.rows.append(alloc, 0);
    var sgr: assistant_pacer.SgrState = .{};
    var hyperlink: ?[]const u8 = null;
    const content_cols = cols -| base_gutter;
    var col: u16 = base_gutter + 1;
    var continuation = if (literal_command) null else assistantContinuation(text, 0);
    var word_breaks: WordBreaks = .{};
    var has_word_on_row = false;
    var row_has_content = false;
    var zero_width_run_bytes: usize = 0;
    var i: usize = 0;
    var prose_fit = if (literal_command) ProseFit{ .end = 0, .next = 0, .has_wide_units = false } else ProseFit.init(text, 0, content_cols);
    while (i < text.len) {
        try build_checkpoint.tick(checkpoint);
        if (!literal_command and !prose_fit.recorded and i == prose_fit.end and prose_fit.end == prose_fit.next and i > 0 and text[i] != '\n' and text[i] != '\r') {
            word_breaks.record(.{
                .start = out.items.len,
                .end = out.items.len,
                .source_end = i,
                .sgr = sgr,
                .hyperlink = hyperlink,
                .has_preceding_word = false,
            });
            prose_fit.recorded = true;
        }
        if (!row_has_content and !literal_command) {
            if (infeasibleMarkerEnd(text, i, base_gutter, cols)) |marker_end| {
                i = marker_end;
                continue;
            }
        }

        if (source_map) |map| try map.record(alloc, i, out.items.len);
        const ch = text[i];

        if (ch == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            const seq = text[i..end];
            sgr.apply(seq);
            if (osc8Update(seq)) |update| switch (update) {
                .open => |open| hyperlink = open,
                .close => hyperlink = null,
            };
            if (base_gutter == 0 or row_has_content) try out.appendSlice(alloc, seq);
            i = end;
            continue;
        }

        if (ch == '\r' or ch == '\n') {
            if (literal_command and !row_has_content) {
                try appendAssistantRowStart(alloc, &out, base_gutter, sgr, hyperlink, true);
            }
            if (base_gutter > 0 and row_has_content) try closeAssistantRowStyles(alloc, &out, sgr, hyperlink);
            try out.append(alloc, ch);
            col = base_gutter + 1;
            i += 1;
            if (ch == '\n') if (source_map) |map| try map.rows.append(alloc, i);
            if (finalized_prefix_bytes) |bytes| {
                if (i == finalized_source_end) bytes.* = out.items.len;
            }
            continuation = if (literal_command) null else assistantContinuation(text, i);
            word_breaks = .{};
            has_word_on_row = false;
            row_has_content = false;
            zero_width_run_bytes = 0;
            if (!literal_command) prose_fit = ProseFit.init(text, i, content_cols);
            continue;
        }
        if (ch == '\t') {
            if (base_gutter > 0 and !row_has_content) {
                try appendAssistantRowStart(alloc, &out, base_gutter, sgr, hyperlink, literal_command);
                row_has_content = true;
            }
            const next_col = display_width.nextTabStopColumn(col, cols);
            try out.appendNTimes(alloc, ' ', next_col -| col);
            col = @max(col, next_col);
            i += 1;
            zero_width_run_bytes = 0;
            continue;
        }
        if (ch < 32) {
            if (base_gutter == 0 or row_has_content) try out.append(alloc, ch);
            i += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(text, i);
        const w_usize = unit.cell_width;
        if (w_usize == 0) {
            if (literal_command and
                zero_width_run_bytes +| unit.byte_len > literal_command_zero_width_row_byte_limit)
            {
                col = try appendAssistantContinuation(
                    alloc,
                    &out,
                    sgr,
                    hyperlink,
                    continuation,
                    cols,
                    base_gutter,
                    1,
                    true,
                );
                word_breaks = .{};
                has_word_on_row = false;
                row_has_content = true;
                zero_width_run_bytes = 0;
                if (source_map) |map| try map.rows.append(alloc, i);
            }
            if (base_gutter > 0 and !row_has_content) {
                try appendAssistantRowStart(alloc, &out, base_gutter, sgr, hyperlink, literal_command);
                row_has_content = true;
            }
            if (source_map) |map| try map.record(alloc, i, out.items.len);
            try out.appendSlice(alloc, text[i .. i + unit.byte_len]);
            if (literal_command) zero_width_run_bytes += unit.byte_len;
            i += unit.byte_len;
            continue;
        } else if (literal_command) {
            zero_width_run_bytes = 0;
        }
        const replace_wide_unit = replace_wide_runes_at_one_content_col and content_cols == 1 and w_usize == 2;
        const w: u16 = if (replace_wide_unit) 1 else @intCast(w_usize);

        if (ch == ' ' and display_width.shouldWrapAt(col, w, cols)) {
            var moved_for_orphan = false;
            if (word_breaks.last) |word_break| {
                const next_word_start = i + unit.byte_len;
                if (!prose_fit.has_wide_units and remainingWordWidth(text, next_word_start) > 0 and
                    isFinalWordOnLine(text, next_word_start) and
                    wordBreakFits(out.items[word_break.end..], text, next_word_start, continuation, cols, base_gutter))
                {
                    const next_width = firstVisibleWidth(text[next_word_start..]) orelse w;
                    if (try reflowAtWordBreak(
                        alloc,
                        &out,
                        word_break,
                        continuation,
                        cols,
                        base_gutter,
                        next_width,
                        literal_command,
                        source_map,
                    )) |reflowed_col| {
                        col = reflowed_col;
                        word_breaks = .{};
                        has_word_on_row = true;
                        row_has_content = true;
                        moved_for_orphan = true;
                        if (source_map) |map| try map.rows.append(alloc, word_break.source_end);
                        if (!literal_command) prose_fit = ProseFit.init(text, word_break.source_end, cols -| base_gutter -| @as(u16, @intCast(if (continuation) |prefix| continuationWidth(prefix) else 0)));
                    }
                }
            }
            if (!moved_for_orphan) {
                col = try appendAssistantContinuation(
                    alloc,
                    &out,
                    sgr,
                    hyperlink,
                    continuation,
                    cols,
                    base_gutter,
                    w,
                    literal_command,
                );
                word_breaks = .{};
                has_word_on_row = false;
                row_has_content = true;
                i += unit.byte_len;
                if (source_map) |map| try map.rows.append(alloc, i);
                if (!literal_command) prose_fit = ProseFit.init(text, i, cols -| (col - 1));
                continue;
            }
        }

        if (display_width.shouldWrapAt(col, w, cols)) {
            if (word_breaks.last) |word_break| {
                var break_to_use = word_break;
                if (word_breaks.previous) |previous| {
                    if (!prose_fit.has_wide_units and previous.has_preceding_word and
                        isFinalWordOnLine(text, i) and
                        wordBreakFits(out.items[previous.end..], text, i, continuation, cols, base_gutter))
                    {
                        break_to_use = previous;
                    }
                }

                if (try reflowAtWordBreak(
                    alloc,
                    &out,
                    break_to_use,
                    continuation,
                    cols,
                    base_gutter,
                    w,
                    literal_command,
                    source_map,
                )) |reflowed_col| {
                    col = reflowed_col;
                    word_breaks = .{};
                    row_has_content = true;
                    if (source_map) |map| try map.rows.append(alloc, break_to_use.source_end);
                    if (!literal_command) prose_fit = ProseFit.init(text, break_to_use.source_end, cols -| base_gutter -| @as(u16, @intCast(if (continuation) |prefix| continuationWidth(prefix) else 0)));
                }
            }
        }

        if (display_width.shouldWrapAt(col, w, cols)) {
            col = try appendAssistantContinuation(
                alloc,
                &out,
                sgr,
                hyperlink,
                continuation,
                cols,
                base_gutter,
                w,
                literal_command,
            );
            word_breaks = .{};
            has_word_on_row = false;
            row_has_content = true;
            if (source_map) |map| try map.rows.append(alloc, i);
            if (!literal_command) prose_fit = ProseFit.init(text, i, cols -| (col - 1));
        }

        if (base_gutter > 0 and !row_has_content) {
            try appendAssistantRowStart(alloc, &out, base_gutter, sgr, hyperlink, literal_command);
            row_has_content = true;
        }

        if (source_map) |map| try map.record(alloc, i, out.items.len);
        const space_start = out.items.len;
        if (replace_wide_unit) {
            try out.append(alloc, '?');
        } else {
            try out.appendSlice(alloc, text[i .. i + unit.byte_len]);
        }
        col += w;
        if (ch == ' ' and has_word_on_row and !isContinuationMarkerSeparator(col - 1, continuation, base_gutter)) {
            word_breaks.record(.{
                .start = space_start,
                .end = out.items.len,
                .source_end = i + unit.byte_len,
                .sgr = sgr,
                .hyperlink = hyperlink,
                .has_preceding_word = word_breaks.last != null,
            });
        } else if (ch != ' ') {
            has_word_on_row = true;
        }
        i += unit.byte_len;
    }

    if (source_map) |map| try map.record(alloc, text.len, out.items.len);
    if (literal_command and !row_has_content) {
        try appendAssistantRowStart(alloc, &out, base_gutter, sgr, hyperlink, true);
    }

    return out.toOwnedSlice(alloc);
}

fn closeAssistantRowStyles(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
) !void {
    if (sgr.isActive()) try out.appendSlice(alloc, "\x1b[0m");
    if (hyperlink != null) try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
}

fn appendAssistantRowStart(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    base_gutter: u16,
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    literal_command: bool,
) !void {
    if (literal_command and base_gutter >= 2) {
        try out.appendSlice(alloc, "│ ");
        try out.appendNTimes(alloc, ' ', base_gutter - 2);
    } else {
        try out.appendNTimes(alloc, ' ', base_gutter);
    }
    if (sgr.isActive()) {
        var reopen: [64]u8 = undefined;
        const n = sgr.writeOpens(reopen[0..]);
        try out.appendSlice(alloc, reopen[0..n]);
    }
    if (hyperlink) |open| try out.appendSlice(alloc, open);
}

pub fn gutterWidth(cols: u16) u16 {
    return if (cols >= 3) 2 else if (cols == 2) 1 else 0;
}

/// Glyph that opens each transcript assistant message in its gutter, the
/// turn's final answer included; the message's later blocks have none. It is
/// a quiet tertiary marker: the answer text carries the emphasis.
const prose_marker = "●";

/// Replaces the first row's two-cell gutter with the prose marker. Visible
/// width is unchanged, so wrapping decisions stay identical; recorded source
/// coordinates past the marker shift by the inserted bytes.
fn applyProseMarker(
    alloc: Allocator,
    wrapped: []u8,
    finalized_prefix_bytes: ?*usize,
    source_map: ?*RetentionSourceMap,
) ![]u8 {
    var start: usize = 0;
    while (start < wrapped.len and wrapped[start] == '\n') : (start += 1) {}
    if (wrapped.len - start < 2 or !std.mem.eql(u8, wrapped[start .. start + 2], "  ")) return wrapped;
    // Blank prose (a whitespace-only streaming tail) stays blank.
    if (std.mem.trim(u8, wrapped[start..], " \n").len == 0) return wrapped;
    const style = shared_theme.roleStyle(.assistant);
    const reset = "\x1b[0m";
    const marker_len = style.len + prose_marker.len + reset.len + 1;
    const out = alloc.alloc(u8, wrapped.len - 2 + marker_len) catch |err| {
        mem_utils.free(alloc, wrapped);
        return err;
    };
    @memcpy(out[0..start], wrapped[0..start]);
    var cursor = start;
    for ([_][]const u8{ style, prose_marker, reset, " " }) |part| {
        @memcpy(out[cursor .. cursor + part.len], part);
        cursor += part.len;
    }
    @memcpy(out[cursor..], wrapped[start + 2 ..]);
    mem_utils.free(alloc, wrapped);
    const delta = marker_len - 2;
    if (finalized_prefix_bytes) |bytes| {
        if (bytes.* > start) bytes.* += delta;
    }
    if (source_map) |map| {
        for (map.points.items) |*point| {
            if (point.rendered > start) point.rendered += delta;
        }
    }
    return out;
}

pub fn prefixStructuralRows(alloc: Allocator, bytes: []const u8, gutter: u16) ![]u8 {
    if (gutter == 0 or bytes.len == 0) return mem_utils.dupe(alloc, bytes);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var line_start: usize = 0;
    while (line_start < bytes.len) {
        const newline = std.mem.indexOfScalarPos(u8, bytes, line_start, '\n');
        const line_end = newline orelse bytes.len;
        if (firstVisibleWidth(bytes[line_start..line_end]) != null) {
            try out.appendNTimes(alloc, ' ', gutter);
        }
        try out.appendSlice(alloc, bytes[line_start..line_end]);
        if (newline) |_| try out.append(alloc, '\n');
        line_start = line_end + 1;
    }
    return out.toOwnedSlice(alloc);
}

/// `bytes` is owned by the caller. `finalized_prefix_bytes` ends after the
/// last source hard newline and excludes soft wraps from the unfinished line.
pub const TranscriptAssistantWrap = struct {
    bytes: []u8,
    finalized_prefix_bytes: usize,
};

pub fn wrapTranscriptAssistantTextWithFinalityInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    marked: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !TranscriptAssistantWrap {
    var finalized_prefix_bytes: usize = 0;
    const unmarked = try wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutterWidth(cols),
        true,
        false,
        checkpoint,
        &finalized_prefix_bytes,
        null,
    );
    const bytes = if (marked) try applyProseMarker(alloc, unmarked, &finalized_prefix_bytes, null) else unmarked;
    return .{
        .bytes = bytes,
        .finalized_prefix_bytes = finalized_prefix_bytes,
    };
}

pub const RetentionSourceMap = struct {
    pub const Point = struct { source: usize, rendered: usize };
    rows: std.ArrayList(usize) = .empty,
    points: std.ArrayList(Point) = .empty,

    pub fn deinit(self: *RetentionSourceMap, alloc: Allocator) void {
        self.rows.deinit(alloc);
        self.points.deinit(alloc);
    }

    fn record(self: *RetentionSourceMap, alloc: Allocator, source: usize, rendered: usize) !void {
        try self.points.append(alloc, .{ .source = source, .rendered = rendered });
    }

    fn boundary(self: RetentionSourceMap, comptime field: enum { source, rendered }, offset: usize) Point {
        var lo: usize = 0;
        var hi = self.points.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (@field(self.points.items[mid], @tagName(field)) <= offset) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) .{ .source = 0, .rendered = 0 } else self.points.items[lo - 1];
    }

    pub fn sourceAt(self: RetentionSourceMap, rendered: usize) usize {
        return self.boundary(.rendered, rendered).source;
    }

    pub fn renderedAt(self: RetentionSourceMap, source: usize) usize {
        return self.boundary(.source, source).rendered;
    }
};

/// Caller-owned source coordinates emitted by the actual wrapping decisions.
/// Generated gutters and presentation controls never split an input display unit.
/// `marked` matches the entry's prose marker so rendered offsets line up.
pub fn retentionSourceMap(alloc: Allocator, text: []const u8, cols: u16, marked: bool) !RetentionSourceMap {
    var map: RetentionSourceMap = .{};
    errdefer map.deinit(alloc);
    const unmarked = try wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutterWidth(cols),
        true,
        false,
        null,
        null,
        &map,
    );
    const wrapped = if (marked) try applyProseMarker(alloc, unmarked, null, &map) else unmarked;
    defer mem_utils.free(alloc, wrapped);
    var leading: usize = 0;
    while (leading < wrapped.len and wrapped[leading] == '\n') : (leading += 1) {}
    const skip = @min(leading, map.rows.items.len);
    std.mem.copyForwards(usize, map.rows.items, map.rows.items[skip..]);
    map.rows.items.len -= skip;
    for (map.points.items) |*point| point.rendered -|= leading;
    return map;
}

pub fn retentionSourceRows(alloc: Allocator, text: []const u8, cols: u16) ![]usize {
    var map = try retentionSourceMap(alloc, text, cols, true);
    defer map.deinit(alloc);
    return map.rows.toOwnedSlice(alloc);
}

/// Reflow canonical command output as literal terminal text. Every physical
/// row owns its gutter; Markdown continuation markers are deliberately not
/// interpreted, and tabs advance to the terminal's absolute eight-column
/// stops. The returned slice is owned by the caller.
pub fn wrapLiteralCommandOutput(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    const gutter = if (cols >= 3) @as(u16, 2) else @as(u16, 0);
    return wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutter,
        true,
        true,
        null,
        null,
        null,
    );
}

pub fn wrapLiteralToolOutputInterruptible(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    const gutter = if (cols >= 4) @as(u16, 3) else if (cols >= 3) @as(u16, 2) else @as(u16, 0);
    return wrapAssistantTextWithBaseGutter(
        alloc,
        text,
        cols,
        gutter,
        true,
        true,
        checkpoint,
        null,
        null,
    );
}

pub const LiteralCommandOutputPrefix = struct {
    bytes: []u8,
    has_more: bool,

    pub fn deinit(self: *LiteralCommandOutputPrefix, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
        self.* = undefined;
    }
};

/// Bounded compact projection. It retains three rows of lookahead so the
/// assistant wrapper's word/orphan decision for the admitted rows is stable,
/// but never scans or allocates in proportion to an oversized record.
pub fn wrapLiteralCommandOutputPrefix(
    alloc: Allocator,
    text: []const u8,
    cols: u16,
    row_limit: usize,
) !LiteralCommandOutputPrefix {
    if (row_limit == 0 or cols == 0) {
        return .{
            .bytes = try alloc.alloc(u8, 0),
            .has_more = text.len > 0,
        };
    }

    const lookahead_rows = row_limit +| 3;
    const source_end = literalLookaheadEnd(text, cols, lookahead_rows);
    const wrapped = try wrapLiteralCommandOutput(alloc, text[0..source_end], cols);
    defer mem_utils.free(alloc, wrapped);
    const prefix = literalPhysicalRowPrefix(wrapped, row_limit);
    return .{
        .bytes = try mem_utils.dupe(alloc, prefix),
        .has_more = source_end < text.len or
            literalHardLineCount(wrapped) > row_limit,
    };
}

fn literalLookaheadEnd(text: []const u8, cols: u16, row_limit: usize) usize {
    const gutter: u16 = if (cols >= 3) 2 else 0;
    var col: u16 = gutter + 1;
    var rows: usize = 1;
    var zero_width_run_bytes: usize = 0;
    var index: usize = 0;
    while (index < text.len and rows <= row_limit) {
        const byte = text[index];
        if (byte == '\r' or byte == '\n') {
            rows += 1;
            col = gutter + 1;
            zero_width_run_bytes = 0;
            index += 1;
            continue;
        }
        if (byte == '\t') {
            col = display_width.nextTabStopColumn(col, cols);
            zero_width_run_bytes = 0;
            index += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        const width_usize = unit.cell_width;
        if (width_usize == 0) {
            if (zero_width_run_bytes +| unit.byte_len > literal_command_zero_width_row_byte_limit) {
                rows += 1;
                col = gutter + 1;
                zero_width_run_bytes = 0;
                if (rows > row_limit) break;
            }
            zero_width_run_bytes += unit.byte_len;
            index += unit.byte_len;
            continue;
        }
        zero_width_run_bytes = 0;
        const width: u16 = @intCast(width_usize);
        if (display_width.shouldWrapAt(col, width, cols)) {
            rows += 1;
            col = gutter + 1;
            if (rows > row_limit) break;
        }
        col +|= width;
        index += unit.byte_len;
    }
    return index;
}

pub fn literalHardLineCount(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    return std.mem.count(u8, bytes, "\n") + 1;
}

fn literalPhysicalRowPrefix(bytes: []const u8, row_count: usize) []const u8 {
    var rows: usize = 1;
    for (bytes, 0..) |byte, index| {
        if (byte != '\n') continue;
        if (rows == row_count) return bytes[0..index];
        rows += 1;
    }
    return bytes;
}

fn appendAssistantContinuation(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sgr: assistant_pacer.SgrState,
    hyperlink: ?[]const u8,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: u16,
    literal_command: bool,
) !u16 {
    try closeAssistantRowStyles(alloc, out, sgr, hyperlink);
    try out.append(alloc, '\n');

    if (literal_command and base_gutter >= 2) {
        try out.appendSlice(alloc, "│ ");
        try out.appendNTimes(alloc, ' ', base_gutter - 2);
    } else {
        try out.appendNTimes(alloc, ' ', base_gutter);
    }
    var col: u16 = base_gutter + 1;
    if (continuation) |prefix| {
        const indent = continuationWidth(prefix);
        const width: usize = cols;
        const total_indent = @as(usize, base_gutter) + indent;
        if (total_indent < width and @as(usize, next_width) <= width - total_indent) {
            switch (prefix) {
                .list_indent => try out.appendNTimes(alloc, ' ', indent),
                .blockquote => |blockquote| {
                    try out.appendNTimes(alloc, ' ', blockquote.indent);
                    const open = shared_theme.roleStyle(.border);
                    for (0..blockquote.depth) |_| {
                        try out.appendSlice(alloc, open);
                        try out.appendSlice(alloc, "\xe2\x94\x82 ");
                        try out.appendSlice(alloc, shared_theme.closingFor(open));
                    }
                },
            }
            col = @intCast(total_indent + 1);
        }
    }
    if (sgr.isActive()) {
        var reopen: [64]u8 = undefined;
        const n = sgr.writeOpens(reopen[0..]);
        try out.appendSlice(alloc, reopen[0..n]);
    }
    if (hyperlink) |open| try out.appendSlice(alloc, open);
    return col;
}

fn reflowAtWordBreak(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    word_break: WordBreak,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
    next_width: u16,
    literal_command: bool,
    source_map: ?*RetentionSourceMap,
) !?u16 {
    const suffix = out.items[word_break.end..];
    const suffix_width = display_width.visibleWidthIgnoringAnsi(suffix);
    const first_width = firstVisibleWidth(suffix) orelse next_width;
    const local_indent = if (continuation) |prefix| continuationWidth(prefix) else 0;
    const indent = @as(usize, base_gutter) + local_indent;
    if (indent >= cols or suffix_width + next_width > @as(usize, cols) - indent) return null;

    var replacement: std.ArrayList(u8) = .empty;
    defer replacement.deinit(alloc);
    const col = try appendAssistantContinuation(
        alloc,
        &replacement,
        word_break.sgr,
        word_break.hyperlink,
        continuation,
        cols,
        base_gutter,
        first_width,
        literal_command,
    );
    try out.replaceRange(alloc, word_break.start, word_break.end - word_break.start, replacement.items);
    if (source_map) |map| {
        var index = map.points.items.len;
        while (index > 0) {
            index -= 1;
            const point = &map.points.items[index];
            if (point.rendered < word_break.start or (point.rendered == word_break.start and word_break.start != word_break.end)) break;
            if (point.rendered >= word_break.end) {
                point.rendered = word_break.start + replacement.items.len + point.rendered - word_break.end;
            } else {
                point.rendered = word_break.start;
            }
        }
    }
    return col + @as(u16, @intCast(suffix_width));
}

fn osc8Update(seq: []const u8) ?Osc8Update {
    if (!std.mem.startsWith(u8, seq, "\x1b]8;")) return null;
    const terminator_len: usize = if (seq[seq.len - 1] == 0x07)
        1
    else if (seq[seq.len - 2] == 0x1b and seq[seq.len - 1] == '\\')
        2
    else
        return null;
    const payload = seq[4 .. seq.len - terminator_len];
    const separator = std.mem.indexOfScalar(u8, payload, ';') orelse return null;
    return if (separator + 1 == payload.len) .close else .{ .open = seq };
}

fn firstVisibleWidth(text: []const u8) ?u16 {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            i = end;
            continue;
        }
        if (text[i] < 32) return null;
        const unit = display_width.displayUnitAt(text, i);
        if (unit.cell_width > 0) return @intCast(unit.cell_width);
        i += unit.byte_len;
    }
    return null;
}

/// Returns the end of a row-leading footnote or definition marker that cannot
/// fit within `cols` together with the next visible rune.
fn infeasibleMarkerEnd(text: []const u8, start: usize, base_gutter: u16, cols: u16) ?usize {
    const marker: MarkerPrefix = if (footnotePrefix(text, start)) |prefix|
        prefix
    else if (definitionPrefixEnd(text, start)) |end|
        .{ .end = end, .indent = 2 }
    else
        return null;
    const next_width = firstVisibleWidth(text[marker.end..]) orelse 1;
    if (@as(usize, base_gutter) + marker.indent + next_width <= cols) return null;
    return marker.end;
}

fn isContinuationMarkerSeparator(
    col_before_space: u16,
    continuation: ?AssistantContinuation,
    base_gutter: u16,
) bool {
    const prefix = continuation orelse return false;
    return col_before_space == base_gutter + continuationWidth(prefix);
}

fn wordBreakFits(
    suffix: []const u8,
    text: []const u8,
    word_start: usize,
    continuation: ?AssistantContinuation,
    cols: u16,
    base_gutter: u16,
) bool {
    const indent = @as(usize, base_gutter) + if (continuation) |prefix| continuationWidth(prefix) else 0;
    if (indent >= cols) return false;
    const available = @as(usize, cols) - indent;
    return display_width.visibleWidthIgnoringAnsi(suffix) + remainingWordWidth(text, word_start) <= available;
}

fn remainingWordWidth(text: []const u8, start: usize) usize {
    var width: usize = 0;
    var i = start;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            i = end;
            continue;
        }
        if (text[i] == ' ' or text[i] == '\r' or text[i] == '\n') break;
        const unit = display_width.displayUnitAt(text, i);
        width += unit.cell_width;
        i += unit.byte_len;
    }
    return width;
}

fn isFinalWordOnLine(text: []const u8, start: usize) bool {
    var i = start;
    var passed_current_word = false;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            i = end;
            continue;
        }
        if (text[i] == '\r' or text[i] == '\n') return true;
        if (text[i] == ' ') {
            passed_current_word = true;
            i += 1;
            continue;
        }
        if (passed_current_word) return false;
        const rune = display_width.decodeNextRune(text, i);
        i += rune.len;
    }
    return true;
}

fn continuationWidth(continuation: AssistantContinuation) usize {
    return switch (continuation) {
        .list_indent => |indent| indent,
        .blockquote => |blockquote| blockquote.indent + 2 * blockquote.depth,
    };
}

/// Recognizes MarkdownProcessor's list, definition, and blockquote prefixes, including
/// pacer-inserted dim reassertions between visible marker characters.
fn assistantContinuation(text: []const u8, line_start: usize) ?AssistantContinuation {
    if (listContinuationIndentWidth(text, line_start)) |indent| {
        return .{ .list_indent = indent };
    }
    if (definitionPrefixEnd(text, line_start) != null) {
        return .{ .list_indent = 2 };
    }
    if (footnotePrefix(text, line_start)) |prefix| {
        return .{ .list_indent = prefix.indent };
    }
    if (footnoteContinuationIndent(text, line_start)) |indent| {
        return .{ .list_indent = indent };
    }

    var i = line_start;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    const indent = i - line_start;
    var depth: usize = 0;
    while (blockquoteMarkerEnd(text, i)) |end| {
        depth += 1;
        i = end;
    }
    if (depth > 0) return .{ .blockquote = .{ .indent = indent, .depth = depth } };
    return if (proseIndent(text, line_start)) |width| .{ .list_indent = width } else null;
}

fn proseIndent(text: []const u8, line_start: usize) ?usize {
    var i = line_start;
    var width: usize = 0;
    var line_end: ?usize = null;
    while (i < text.len) {
        switch (text[i]) {
            ' ' => {
                width += 1;
                i += 1;
            },
            0x1b => {
                // Bound control parsing to this logical line, including incomplete tails.
                if (line_end == null) {
                    var end = i;
                    while (end < text.len and text[end] != '\r' and text[end] != '\n') : (end += 1) {}
                    line_end = end;
                }
                const sequence_end = display_width.ansiSequenceEnd(text[0..line_end.?], i);
                const seq = text[i..sequence_end];
                if (seq.len < 3) return null;
                const sgr = std.mem.startsWith(u8, seq, "\x1b[") and seq[seq.len - 1] == 'm';
                if (!sgr and osc8Update(seq) == null) return null;
                i = sequence_end;
            },
            0...8, 9...13, 14...26, 28...31, 127 => return null,
            else => return if (width > 0) width else null,
        }
    }
    return null;
}

fn definitionPrefixEnd(text: []const u8, start: usize) ?usize {
    const dim_open = "\x1b[2m";
    const dim_close = "\x1b[22m";

    var i = start;
    if (!std.mem.startsWith(u8, text[i..], dim_open)) return null;
    i += dim_open.len;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (!std.mem.startsWith(u8, text[i..], dim_close)) return null;
    return i + dim_close.len;
}

const MarkerPrefix = struct {
    end: usize,
    indent: usize,
};

fn footnotePrefix(text: []const u8, start: usize) ?MarkerPrefix {
    var i = footnoteDimOpenEnd(text, start) orelse return null;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != '[') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);

    var digits: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') {
        digits += 1;
        i += 1;
        i = skipPacerDimReassertions(text, i);
    }
    if (digits == 0 or i >= text.len or text[i] != ']') return null;
    i += 1;
    i = skipPacerDimReassertions(text, i);
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;
    const close_end = footnotePrefixBoundaryEnd(text, i) orelse return null;
    return .{ .end = close_end, .indent = digits + 3 };
}

fn footnoteContinuationIndent(text: []const u8, start: usize) ?usize {
    var i = footnoteDimOpenEnd(text, start) orelse return null;

    var indent: usize = 0;
    while (true) {
        i = skipPacerDimReassertions(text, i);
        if (i >= text.len or text[i] != ' ') break;
        indent += 1;
        i += 1;
    }
    if (indent < 4) return null;
    _ = footnotePrefixBoundaryEnd(text, i) orelse return null;
    return indent;
}

fn footnotePrefixBoundaryEnd(text: []const u8, start: usize) ?usize {
    if (dimCloseEnd(text, start)) |end| return end;
    const reassert = "\x1b[0m\x1b[2m";
    if (std.mem.startsWith(u8, text[start..], reassert)) return start + reassert.len;
    return null;
}

fn footnoteDimOpenEnd(text: []const u8, start: usize) ?usize {
    const reset = "\x1b[0m";
    const dim_open = "\x1b[2m";

    var i = start;
    if (std.mem.startsWith(u8, text[i..], reset)) i += reset.len;
    if (!std.mem.startsWith(u8, text[i..], dim_open)) return null;
    while (std.mem.startsWith(u8, text[i..], dim_open)) : (i += dim_open.len) {}
    return i;
}

fn dimCloseEnd(text: []const u8, start: usize) ?usize {
    if (std.mem.startsWith(u8, text[start..], "\x1b[22m")) return start + "\x1b[22m".len;
    if (std.mem.startsWith(u8, text[start..], "\x1b[0m")) return start + "\x1b[0m".len;
    return null;
}

/// One quote rail, `│ ` in the border role as `writeRule` emits it, with any
/// pacer reassertions of that role between its cells. Builtin dark and light
/// borders are recognized too so rows written before a theme flip measure.
fn blockquoteMarkerEnd(text: []const u8, start: usize) ?usize {
    const vertical_rule = "\xe2\x94\x82";
    const opens = [_][]const u8{
        shared_theme.roleStyle(.border),
        shared_theme.reirin_dark.divider_style,
        shared_theme.reirin_light.divider_style,
    };
    for (opens) |open| {
        if (open.len == 0 or !std.mem.startsWith(u8, text[start..], open)) continue;
        var i = start + open.len;
        i = skipPacerReassertions(text, i, open);
        if (!std.mem.startsWith(u8, text[i..], vertical_rule)) continue;
        i += vertical_rule.len;
        i = skipPacerReassertions(text, i, open);
        if (i >= text.len or text[i] != ' ') continue;
        i += 1;
        i = skipPacerReassertions(text, i, open);
        const close = shared_theme.closingFor(open);
        if (!std.mem.startsWith(u8, text[i..], close)) continue;
        return i + close.len;
    }
    return null;
}

/// Skips the pacer's `reset + open` restores of one tracked style.
fn skipPacerReassertions(text: []const u8, start: usize, open: []const u8) usize {
    const reset = "\x1b[0m";
    var i = start;
    while (std.mem.startsWith(u8, text[i..], reset) and std.mem.startsWith(u8, text[i + reset.len ..], open)) {
        i += reset.len + open.len;
    }
    return i;
}

/// Recognizes MarkdownProcessor's list prefix and pacer dim reassertions.
fn listContinuationIndentWidth(text: []const u8, line_start: usize) ?usize {
    const dim_open = "\x1b[2m";
    const dim_close = "\x1b[22m";
    const bullet = "\xe2\x80\xa2";

    var i = line_start;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    const indent = i - line_start;
    if (taskMarkerWidth(text, i)) |task_width| return indent + task_width;
    if (!std.mem.startsWith(u8, text[i..], dim_open)) return null;
    i += dim_open.len;
    i = skipPacerDimReassertions(text, i);

    if (dimTaskMarkerWidth(text, i)) |task_width| return indent + task_width;

    if (std.mem.startsWith(u8, text[i..], bullet)) {
        i += bullet.len;
        i = skipPacerDimReassertions(text, i);
        if (i >= text.len or text[i] != ' ') return null;
        i += 1;
        i = skipPacerDimReassertions(text, i);
        if (!std.mem.startsWith(u8, text[i..], dim_close)) return null;
        return indent + 2;
    }

    var marker_width: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') {
        i += 1;
        marker_width += 1;
        i = skipPacerDimReassertions(text, i);
    }
    if (marker_width == 0 or i >= text.len or (text[i] != '.' and text[i] != ')')) return null;
    i += 1;
    marker_width += 1;
    i = skipPacerDimReassertions(text, i);
    if (!std.mem.startsWith(u8, text[i..], dim_close)) return null;
    i += dim_close.len;
    if (i >= text.len or text[i] != ' ') return null;
    i += 1;

    if (taskMarkerWidth(text, i)) |task_width| return indent + marker_width + 1 + task_width;

    return indent + marker_width + 1;
}

fn dimTaskMarkerWidth(text: []const u8, start: usize) ?usize {
    const dim_close = "\x1b[22m";
    const pending = "\xe2\x98\x90";

    var i = skipPacerDimReassertions(text, start);
    if (!std.mem.startsWith(u8, text[i..], pending)) return null;
    i += pending.len;
    i = skipPacerDimReassertions(text, i);

    var width: usize = 1;
    if (i < text.len and text[i] == ' ') {
        i += 1;
        width += 1;
        i = skipPacerDimReassertions(text, i);
    }
    if (!std.mem.startsWith(u8, text[i..], dim_close)) return null;
    return width;
}

fn taskMarkerWidth(text: []const u8, start: usize) ?usize {
    const dim_open = "\x1b[2m";
    // Recognize both builtin variants plus whatever the active theme set, so
    // completed markers keep measuring correctly under custom themes.
    const completed_opens = [_][]const u8{
        shared_theme.reirin_dark.task_completed_open,
        shared_theme.reirin_light.task_completed_open,
        shared_theme.current().task_completed_open,
    };
    const completed_close = "\x1b[39m";
    const completed = "\xe2\x9c\x93";

    if (std.mem.startsWith(u8, text[start..], dim_open)) {
        return dimTaskMarkerWidth(text, start + dim_open.len);
    }

    var i = start;
    const open_len = for (completed_opens) |open| {
        if (std.mem.startsWith(u8, text[i..], open)) break open.len;
    } else return null;
    i += open_len;
    if (!std.mem.startsWith(u8, text[i..], completed)) return null;
    i += completed.len;
    if (!std.mem.startsWith(u8, text[i..], completed_close)) return null;
    i += completed_close.len;

    var width: usize = 1;
    if (i < text.len and text[i] == ' ') {
        i += 1;
        width += 1;
    }
    return width;
}

fn skipPacerDimReassertions(text: []const u8, start: usize) usize {
    const reassert = "\x1b[0m\x1b[2m";
    var i = start;
    while (std.mem.startsWith(u8, text[i..], reassert)) : (i += reassert.len) {}
    return i;
}

test "wrapAssistantText preserves paragraph indentation, paced prefixes with links, narrow widths, and wide units" {
    const prefix = "\x1b[1m \x1b[0m\x1b[1m  ";
    const link = "\x1b]8;;https://example.com\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    try expectWrapCases(&.{
        .{
            .input = "1. Heading\n   alpha beta gamma delta\n\n  alpha beta gamma delta\nalpha beta gamma delta",
            .cols = 16,
            .expected = "1. Heading\n   alpha beta\n   gamma delta\n\n  alpha beta\n  gamma delta\nalpha beta\ngamma delta",
        },
        .{
            .input = prefix ++ link ++ "alpha beta gamma delta" ++ close ++ "\x1b[0m",
            .cols = 16,
            .expected = prefix ++ link ++ "alpha beta\x1b[0m" ++ close ++ "\n   \x1b[1m" ++ link ++ "gamma delta" ++ close ++ "\x1b[0m",
        },
        .{ .input = "   abcdef", .cols = 3, .expected = "   \nabc\ndef" },
        .{ .input = "  界界界", .cols = 4, .expected = "  界\n  界\n  界" },
    });
}

test "paragraph indentation ignores blank incomplete and non-prose prefixes" {
    for ([_][]const u8{ "   ", "   \nnext", "   \rnext", "  \ttext", "  \x1b[", "  \x1b[\ntext", "  \x1b]8;;unfinished", "  \x1b[Atext" }) |text| {
        try std.testing.expectEqual(@as(?usize, null), proseIndent(text, 0));
    }
    try std.testing.expectEqual(@as(?usize, 3), proseIndent("\x1b[2m \x1b[0m  text", 0));
    try std.testing.expectEqual(@as(?usize, 2), proseIndent(" \x1b]8;;https://example.com\x07 text", 0));
}

test "paragraph indentation preserves finalized source boundaries" {
    const alloc = std.testing.allocator;
    const text = "   alpha beta gamma delta\n  unfinished";
    const partial = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 18, false, null);
    defer alloc.free(partial.bytes);
    const finished = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text ++ "\n", 18, false, null);
    defer alloc.free(finished.bytes);
    try std.testing.expectEqualStrings("     alpha beta\n     gamma delta\n", partial.bytes[0..partial.finalized_prefix_bytes]);
    try std.testing.expectEqualStrings(partial.bytes, finished.bytes[0 .. finished.bytes.len - 1]);
    try std.testing.expectEqual(finished.bytes.len, finished.finalized_prefix_bytes);
}

const WrapCase = struct { input: []const u8, cols: u16, expected: []const u8 };

fn expectWrapCases(cases: []const WrapCase) !void {
    const alloc = std.testing.allocator;
    for (cases) |case| {
        const out = try wrapAssistantText(alloc, case.input, case.cols);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "wrapAssistantText balances paragraph words to avoid a final orphan" {
    try expectWrapCases(&.{
        .{ .input = "alpha beta gamma delta", .cols = 16, .expected = "alpha beta\ngamma delta" },
        // The third word fits after a separator, but taking it would orphan the last.
        .{ .input = "aaaa bbbb cccc dddd", .cols = 16, .expected = "aaaa bbbb\ncccc dddd" },
    });
}

/// One quote rail as the markdown renderer writes it under the dark theme.
const test_quote_rail = shared_theme.reirin_dark.divider_style ++ "\xe2\x94\x82 \x1b[39m";

/// The same rail with every glyph reset-closed, as the pacer streams it.
const test_paced_quote_rule = shared_theme.reirin_dark.divider_style ++ "\xe2\x94\x82\x1b[0m" ++
    shared_theme.reirin_dark.divider_style ++ " \x1b[0m" ++
    shared_theme.reirin_dark.divider_style ++ "\x1b[39m";

test "wrapAssistantText indents list, task, and paced-marker continuations" {
    try expectWrapCases(&.{
        // Word-aware wrapping keeps the continuation under the item text.
        .{
            .input = "\x1b[2m\xe2\x80\xa2 \x1b[22malpha beta gamma delta",
            .cols = 18,
            .expected = "\x1b[2m\xe2\x80\xa2 \x1b[22malpha beta\n  gamma delta",
        },
        // Paced unordered and ordered markers.
        .{
            .input = "\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcdefghij",
            .cols = 7,
            .expected = "\x1b[2m\xe2\x80\xa2\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22mabcde\n  fghij",
        },
        .{
            .input = "\x1b[2m1\x1b[0m\x1b[2m2\x1b[0m\x1b[2m.\x1b[0m\x1b[2m\x1b[22m abcdefgh",
            .cols = 10,
            .expected = "\x1b[2m1\x1b[0m\x1b[2m2\x1b[0m\x1b[2m.\x1b[0m\x1b[2m\x1b[22m abcdef\n    gh",
        },
        // Ordered and nested bullets.
        .{
            .input = "  \x1b[2m12.\x1b[22m abcdefghij",
            .cols = 10,
            .expected = "  \x1b[2m12.\x1b[22m abcd\n      efgh\n      ij",
        },
        .{
            .input = "  \x1b[2m\xe2\x80\xa2 \x1b[22mabcdefgh",
            .cols = 8,
            .expected = "  \x1b[2m\xe2\x80\xa2 \x1b[22mabcd\n    efgh",
        },
        // Styled item text restarts its style after the unstyled indentation.
        .{
            .input = "\x1b[2m\xe2\x80\xa2 \x1b[22m\x1b[1mabcdefghij\x1b[22m",
            .cols = 7,
            .expected = "\x1b[2m\xe2\x80\xa2 \x1b[22m\x1b[1mabcde\x1b[0m\n  \x1b[1mfghij\x1b[22m",
        },
        // Pending and completed task markers, alone, after an ordinal, and nested.
        .{
            .input = "\x1b[2m\xe2\x98\x90 \x1b[22malpha beta gamma delta",
            .cols = 18,
            .expected = "\x1b[2m\xe2\x98\x90 \x1b[22malpha beta\n  gamma delta",
        },
        .{
            .input = shared_theme.reirin_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m alpha beta gamma delta",
            .cols = 18,
            .expected = shared_theme.reirin_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m alpha beta\n  gamma delta",
        },
        .{
            .input = "\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha beta gamma",
            .cols = 20,
            .expected = "\x1b[2m12.\x1b[22m \x1b[2m\xe2\x98\x90 \x1b[22malpha\n      beta gamma",
        },
        .{
            .input = "  " ++ shared_theme.reirin_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m abcdefghij",
            .cols = 10,
            .expected = "  " ++ shared_theme.reirin_dark.task_completed_open ++ "\xe2\x9c\x93\x1b[39m abcdef\n    ghij",
        },
    });
}

test "wrapAssistantText repeats styled and paced blockquote rules on continuation rows" {
    try expectWrapCases(&.{
        .{
            .input = test_quote_rail ++ test_quote_rail ++ "\x1b[1malpha beta gamma delta\x1b[22m",
            .cols = 18,
            .expected = test_quote_rail ++ test_quote_rail ++ "\x1b[1malpha beta\x1b[0m\n" ++
                test_quote_rail ++ test_quote_rail ++ "\x1b[1mgamma delta\x1b[22m",
        },
        .{
            .input = test_paced_quote_rule ++ test_paced_quote_rule ++ "abcdefghijkl",
            .cols = 9,
            .expected = test_paced_quote_rule ++ test_paced_quote_rule ++ "abcde\n" ++
                test_quote_rail ++ test_quote_rail ++ "fghij\n" ++
                test_quote_rail ++ test_quote_rail ++ "kl",
        },
        .{
            .input = test_paced_quote_rule ++ "abcdefghij",
            .cols = 7,
            .expected = test_paced_quote_rule ++ "abcde\n" ++ test_quote_rail ++ "fghij",
        },
    });
}

test "wrapAssistantText reasserts open SGR styles and reopens OSC 8 links across wrap boundaries" {
    const link_open = "\x1b]8;id=reirin-1;https://example.com\x1b\\";
    const link_close = "\x1b]8;;\x1b\\";
    try expectWrapCases(&.{
        .{
            .input = "\x1b[38;5;73mabcdef\x1b[39m",
            .cols = 3,
            .expected = "\x1b[38;5;73mabc\x1b[0m\n\x1b[38;5;73mdef\x1b[39m",
        },
        .{
            .input = "\x1b[1m\x1b[4mabcdef\x1b[24m\x1b[22m",
            .cols = 3,
            .expected = "\x1b[1m\x1b[4mabc\x1b[0m\n\x1b[1m\x1b[4mdef\x1b[24m\x1b[22m",
        },
        // An underlined link split mid-word.
        .{
            .input = link_open ++ "\x1b[4mabcdef\x1b[24m" ++ link_close ++ " tail",
            .cols = 3,
            .expected = link_open ++ "\x1b[4mabc\x1b[0m" ++ link_close ++ "\n" ++
                "\x1b[4m" ++ link_open ++ "def\x1b[24m" ++ link_close ++ "\ntai\nl",
        },
        // An underlined link split at a word-balanced boundary.
        .{
            .input = link_open ++ "\x1b[4malpha beta\x1b[24m" ++ link_close,
            .cols = 6,
            .expected = link_open ++ "\x1b[4malpha\x1b[0m" ++ link_close ++ "\n" ++
                "\x1b[4m" ++ link_open ++ "beta\x1b[24m" ++ link_close,
        },
    });
}

test "wrapAssistantText returns empty at zero width and passes non-SGR ANSI through without counting width" {
    try expectWrapCases(&.{
        .{ .input = "foo", .cols = 0, .expected = "" },
        .{ .input = "a\x1b[Ab", .cols = 2, .expected = "a\x1b[Ab" },
    });
}

test "wrapAssistantText indents dim definition and footnote continuations for plain and paced prefixes" {
    try expectWrapCases(&.{
        .{
            .input = "\x1b[2m  \x1b[22malpha beta gamma delta",
            .cols = 14,
            .expected = "\x1b[2m  \x1b[22malpha beta\n  gamma delta",
        },
        .{
            .input = "\x1b[2m \x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22malpha beta gamma delta",
            .cols = 14,
            .expected = "\x1b[2m \x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22malpha beta\n  gamma delta",
        },
        .{
            .input = "\x1b[2m[1] \x1b[22mabcdefghijkl",
            .cols = 8,
            .expected = "\x1b[2m[1] \x1b[22mabcd\n    efgh\n    ijkl",
        },
        .{
            .input = "\x1b[2m[1] \x1b[0m\x1b[2mabcdefghijkl\x1b[22m",
            .cols = 8,
            .expected = "\x1b[2m[1] \x1b[0m\x1b[2mabcd\x1b[0m\n" ++
                "    \x1b[2mefgh\x1b[0m\n" ++
                "    \x1b[2mijkl\x1b[22m",
        },
    });
}

test "wrapTranscriptAssistantText retains footnote indentation after prose for reset-closed and paced markers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, continuation: []const u8 }{
        .{
            .input = "Forward reference.\n\n" ++
                "\x1b[2m[2] \x1b[0mThis definition appears before its reference and ends with FOOTNOTE_DONE.",
            .continuation = "\n      before its reference",
        },
        .{
            .input = "Forward reference\n\n" ++
                "\x1b[2m[\x1b[0m\x1b[2m1\x1b[0m\x1b[2m]\x1b[0m\x1b[2m \x1b[0m\x1b[2m\x1b[22m" ++
                "The deferred body wraps through a narrow terminal.",
            .continuation = "\n      through a narrow terminal.",
        },
    };
    for (cases) |case| {
        const out = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, case.input, 32, true, null);
        defer alloc.free(out.bytes);
        try std.testing.expect(std.mem.indexOf(u8, out.bytes, case.continuation) != null);
    }
}

test "wrapAssistantText elides infeasible dim footnote markers at narrow widths" {
    const alloc = std.testing.allocator;
    const ascii = "\x1b[2m[1] \x1b[22malphabet";
    var cols: u16 = 1;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantText(alloc, ascii, cols);
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
        if (cols <= 4) {
            try std.testing.expect(std.mem.indexOf(u8, out, "[1]") == null);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, out, "\x1b[2m[1] \x1b[22m"));
        }
    }

    const wide = "\x1b[2m[1] \x1b[22m\xe6\xbc\xa2" ++ "\xe5\xad\x97" ++ "abc";
    cols = 2;
    while (cols <= 7) : (cols += 1) {
        const out = try wrapAssistantText(alloc, wide, cols);
        defer alloc.free(out);

        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) > 0);
        }
    }
}

test "wrapAssistantText reopens a definition link after a wrap" {
    const alloc = std.testing.allocator;
    const link_open = "\x1b]8;id=reirin-definition;https://example.com\x1b\\";
    const link_close = "\x1b]8;;\x1b\\";
    const input =
        "\x1b[2m  \x1b[22m" ++
        link_open ++ "\x1b[4malpha beta\x1b[24m" ++ link_close;
    const out = try wrapAssistantText(alloc, input, 8);
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "\x1b[2m  \x1b[22m" ++ link_open ++ "\x1b[4malpha"));
    try std.testing.expect(std.mem.indexOf(
        u8,
        out,
        "\x1b[0m" ++ link_close ++ "\n  \x1b[4m" ++ link_open ++ "beta\x1b[24m" ++ link_close,
    ) != null);
}

test "wrapAssistantText keeps narrow list task and blockquote rows within terminal width" {
    const alloc = std.testing.allocator;
    const quote = test_quote_rail ++ test_quote_rail;
    const cases = [_]struct { input: []const u8, min_cols: u16, max_cols: u16 }{
        .{ .input = "\x1b[2m\xe2\x98\x90 \x1b[22malphabet", .min_cols = 1, .max_cols = 5 },
        .{ .input = "\x1b[38;5;252m\xe2\x9c\x93\x1b[39m alphabet", .min_cols = 1, .max_cols = 5 },
        .{ .input = "\x1b[2m\xe2\x80\xa2 \x1b[22mabcdefghijkl", .min_cols = 1, .max_cols = 5 },
        .{ .input = "\x1b[2m\xe2\x80\xa2 \x1b[22m\xe6\xbc\xa2\xe5\xad\x97abcdef", .min_cols = 2, .max_cols = 5 },
        .{ .input = quote ++ "abcdefghijkl", .min_cols = 1, .max_cols = 7 },
        .{ .input = quote ++ "\xe6\xbc\xa2\xe5\xad\x97abcdef", .min_cols = 2, .max_cols = 7 },
    };
    for (cases) |case| {
        var cols = case.min_cols;
        while (cols <= case.max_cols) : (cols += 1) {
            const out = try wrapAssistantText(alloc, case.input, cols);
            defer alloc.free(out);
            var lines = std.mem.splitScalar(u8, out, '\n');
            while (lines.next()) |line| {
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            }
        }
    }
}

test "wrapAssistantText keeps Unicode display units intact at row boundaries" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "\u{2600}\u{FE0E}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F1FA}\u{1F1F8}",
        "#\u{FE0F}\u{20E3}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "\u{1F469}\u{200D}\u{1F4BB}",
    };

    for (cases) |unit| {
        const input = try std.fmt.allocPrint(alloc, "a{s}b", .{unit});
        defer alloc.free(input);
        const out = try wrapAssistantText(alloc, input, 3);
        defer alloc.free(out);

        try std.testing.expect(std.mem.indexOf(u8, out, unit) != null);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 3);
        }
    }
}

test "wrapLiteralCommandOutput repeats gutters and uses absolute tab stops" {
    const alloc = std.testing.allocator;
    const out = try wrapLiteralCommandOutput(
        alloc,
        "paragraph words\n\n\tvalue",
        16,
    );
    defer alloc.free(out);

    try std.testing.expectEqualStrings(
        "│ paragraph\n" ++
            "│ words\n" ++
            "│ \n" ++
            "│       value",
        out,
    );
}

test "wrapLiteralCommandOutputPrefix bounds oversized record work" {
    const alloc = std.testing.allocator;
    const input = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(input);
    @memset(input, 'x');

    var prefix = try wrapLiteralCommandOutputPrefix(alloc, input, 20, 5);
    defer prefix.deinit(alloc);
    try std.testing.expect(prefix.has_more);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, prefix.bytes, "\n") + 1);
    try std.testing.expect(prefix.bytes.len < 256);
}

test "wrapLiteralCommandOutput preserves and rows a pathological zero width run" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    try input.append(alloc, 'a');
    const combining_count = literal_command_zero_width_row_byte_limit + 512;
    for (0..combining_count) |_| {
        try input.appendSlice(alloc, "\xcc\x81");
    }

    const out = try wrapLiteralCommandOutput(alloc, input.items, 80);
    defer alloc.free(out);
    try std.testing.expectEqual(combining_count, std.mem.count(u8, out, "\xcc\x81"));
    try std.testing.expect(std.mem.count(u8, out, "\n") > 1);
}

test "a link opening a guttered row keeps its theme color" {
    const alloc = std.testing.allocator;
    const link_style = shared_theme.current().link_style;
    const input = try std.fmt.allocPrint(alloc, "\x1b]8;id=reirin-1;https://example.com\x1b\\{s}\x1b[4mdocs\x1b[24m\x1b[39m\x1b]8;;\x1b\\", .{link_style});
    defer alloc.free(input);
    const out = try wrapAssistantTextWithBaseGutter(alloc, input, 40, 2, false, false, null, null, null);
    defer alloc.free(out);
    // Pre-content escapes are not copied verbatim into a guttered row; the
    // row-start restore must re-emit the link color with the underline.
    try std.testing.expect(std.mem.indexOf(u8, out, link_style) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[4m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "docs") != null);
}

test "CJK assistant prose fills rows with kinsoku and hanging indents" {
    const alloc = std.testing.allocator;
    const input = "\x1b[2m• \x1b[22m中文测试中文测试中文测试中文测试，继续测试。中文测试中文测试中文测试中文测试";
    for ([_]u16{ 20, 32, 40, 60 }) |cols| {
        const out = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, input, cols, false, null);
        defer alloc.free(out.bytes);
        var rows = std.mem.splitScalar(u8, out.bytes, '\n');
        var row: usize = 0;
        while (rows.next()) |line| : (row += 1) {
            const width = display_width.visibleWidthIgnoringAnsi(line);
            try std.testing.expect(width <= cols);
            if (row > 0) try std.testing.expect(std.mem.startsWith(u8, line, "    "));
            const content = std.mem.trimStart(u8, line, " ");
            try std.testing.expect(!std.mem.startsWith(u8, content, "，"));
            try std.testing.expect(!std.mem.startsWith(u8, content, "。"));
            if (rows.index != null) try std.testing.expect(width + 2 >= cols);
        }
    }
}

test "assistant prose measure caps content but leaves literal command width intact" {
    const alloc = std.testing.allocator;
    const text = "界" ** 100;
    for ([_]u16{ 101, 102, 103, 170 }) |cols| {
        const out = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, cols, false, null);
        defer alloc.free(out.bytes);
        var lines = std.mem.splitScalar(u8, out.bytes, '\n');
        const first = lines.next().?;
        try std.testing.expectEqual(@min(@as(usize, cols - 2) / 2 * 2, readable_measure_cells) + 2, display_width.visibleWidthIgnoringAnsi(first));
        while (lines.next()) |line| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 102);
    }
    const literal = try wrapLiteralCommandOutput(alloc, "x" ** 140, 170);
    defer alloc.free(literal);
    try std.testing.expect(std.mem.indexOfScalar(u8, literal, '\n') == null);
}

test "CJK prose retention rows map to intact source boundaries" {
    const alloc = std.testing.allocator;
    const text = "中文测试中文测试中文测试";
    var map = try retentionSourceMap(alloc, text, 10, false);
    defer map.deinit(alloc);
    try std.testing.expectEqualSlices(usize, &.{ 0, 12, 24 }, map.rows.items);
    const wrapped = try wrapTranscriptAssistantTextWithFinalityInterruptible(alloc, text, 10, false, null);
    defer alloc.free(wrapped.bytes);
    const newline = std.mem.indexOfScalar(u8, wrapped.bytes, '\n').?;
    try std.testing.expect(map.renderedAt(12) > newline);
    try std.testing.expectEqual(@as(usize, 12), map.sourceAt(map.renderedAt(12)));
}
