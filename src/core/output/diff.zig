const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const i18n = @import("../i18n/i18n.zig");

const Allocator = std.mem.Allocator;

pub const max_preview_lines: usize = 6;
pub const max_encoded_path_bytes: usize = 4 * 1024;
pub const max_encoded_label_bytes: usize = 4 * 1024;
pub const max_encoded_line_bytes: usize = 4 * 1024;
pub const max_encoded_preview_bytes: usize = 24 * 1024;
pub const max_request_projection_bytes: usize = 32 * 1024;

const LineOp = enum(u8) { equal, add, remove };

pub const diff_block_start_prefix: []const u8 = "\x1b]9050;";
pub const diff_block_end_prefix: []const u8 = "\x1b]9051;";
const osc_bell: u8 = 0x07;
// Canonical diff data is persisted and also sent to models. These markers stay
// English; only typed presentation notices and elisions are localized below.
const trailing_newline_added_marker = "(trailing newline added)";
const trailing_newline_removed_marker = "(trailing newline removed)";

pub const DiffEntry = struct {
    id: u32,
    full: ?FullDiff = null,

    pub fn deinit(self: *DiffEntry, alloc: Allocator) void {
        if (self.full) |full| full.deinit(alloc);
    }
};

pub const FullDiff = struct {
    content: []u8,
    lifecycle_id: types.ToolLifecycleId,

    pub fn deinit(self: FullDiff, alloc: Allocator) void {
        mem_utils.free(alloc, self.content);
        mem_utils.free(alloc, @constCast(self.lifecycle_id.call_id));
    }
};

pub const DiffEntryPayload = struct {
    preview: []u8,
    additions: u32 = 0,
    deletions: u32 = 0,
    full: ?FullDiff = null,
};

pub fn freeDiffEntryPayload(alloc: Allocator, payload: DiffEntryPayload) void {
    mem_utils.free(alloc, payload.preview);
    if (payload.full) |full| full.deinit(alloc);
}

pub fn wrapWithMarkers(alloc: Allocator, id: u32, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var id_buf: [16]u8 = undefined;
    const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{id});

    try out.appendSlice(alloc, diff_block_start_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    try out.appendSlice(alloc, content);
    try out.appendSlice(alloc, diff_block_end_prefix);
    try out.appendSlice(alloc, id_str);
    try out.append(alloc, osc_bell);
    return out.toOwnedSlice(alloc);
}

pub fn markedDiffBlockId(bytes: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, bytes, diff_block_start_prefix)) return null;
    const id_start = diff_block_start_prefix.len;
    const bell_pos = std.mem.indexOfScalarPos(u8, bytes, id_start, osc_bell) orelse
        return null;
    const id_digits = bytes[id_start..bell_pos];
    const id = std.fmt.parseInt(u32, id_digits, 10) catch return null;

    var end_marker: [32]u8 = undefined;
    const end = std.fmt.bufPrint(
        &end_marker,
        "{s}{s}{c}",
        .{ diff_block_end_prefix, id_digits, osc_bell },
    ) catch return null;
    if (!std.mem.endsWith(u8, bytes, end)) return null;
    return id;
}

const DiffLine = struct {
    op: LineOp,
    old_num: ?u32 = null,
    new_num: ?u32 = null,
    text: []const u8,
};

const PreviewOptions = struct {
    max_lines: usize = max_preview_lines,
    max_indexed_lines: usize = canonical_max_indexed_lines,
    max_matrix_cells: usize = canonical_max_matrix_cells,
    max_encoded_line_bytes: usize = max_encoded_line_bytes,
    max_encoded_preview_bytes: usize = max_encoded_preview_bytes,
};

pub const PreviewOp = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const PreviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const PreviewValidationError = error{
    TooManyLines,
    PathTooLong,
    InvalidPathMetadata,
    LineTooLong,
    PreviewTooLarge,
    InvalidLineNumbers,
};

pub const FileChangePreview = struct {
    path: []const u8,
    path_basename_start: usize = 0,
    path_source_truncated: bool = false,
    lines: []const PreviewLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn validate(self: FileChangePreview) PreviewValidationError!void {
        if (self.path.len > max_encoded_path_bytes) return error.PathTooLong;
        if (self.path.len == 0 or self.path_basename_start >= self.path.len) {
            return error.InvalidPathMetadata;
        }
        if (self.lines.len > max_preview_lines) return error.TooManyLines;

        var encoded_bytes: usize = 0;
        var addition_rows: usize = 0;
        var deletion_rows: usize = 0;
        var elision_rows: usize = 0;
        var notice_rows: usize = 0;
        for (self.lines) |line| {
            if (line.text.len > max_encoded_line_bytes) return error.LineTooLong;
            encoded_bytes = std.math.add(usize, encoded_bytes, line.text.len) catch
                return error.PreviewTooLarge;
            if (encoded_bytes > max_encoded_preview_bytes) return error.PreviewTooLarge;

            const valid_numbers = switch (line.op) {
                .context => line.old_line != null and line.old_line.? > 0 and
                    line.new_line != null and line.new_line.? > 0,
                .addition => line.old_line == null and line.new_line != null and line.new_line.? > 0,
                .deletion => line.old_line != null and line.old_line.? > 0 and line.new_line == null,
                .elision, .notice => line.old_line == null and line.new_line == null,
            };
            if (!valid_numbers) return error.InvalidLineNumbers;

            switch (line.op) {
                .context => {},
                .addition => addition_rows += 1,
                .deletion => deletion_rows += 1,
                .elision => elision_rows += 1,
                .notice => notice_rows += 1,
            }
        }

        if (elision_rows > 1) return error.InvalidLineNumbers;
        if (self.additions == 0 and self.deletions == 0) {
            if (self.lines.len != 1 or notice_rows != 1) return error.InvalidLineNumbers;
            return;
        }
        if (notice_rows != 0 or addition_rows + deletion_rows == 0) {
            return error.InvalidLineNumbers;
        }
        if (addition_rows > self.additions or deletion_rows > self.deletions) {
            return error.InvalidLineNumbers;
        }
    }

    pub fn eql(a: FileChangePreview, b: FileChangePreview) bool {
        if (!std.mem.eql(u8, a.path, b.path)) return false;
        if (a.path_basename_start != b.path_basename_start) return false;
        if (a.path_source_truncated != b.path_source_truncated) return false;
        if (a.lines.len != b.lines.len) return false;
        for (a.lines, b.lines) |a_line, b_line| {
            if (!previewLineEql(a_line, b_line)) return false;
        }
        return a.additions == b.additions and
            a.deletions == b.deletions and
            a.truncated == b.truncated;
    }
};

fn previewLineEql(a: PreviewLine, b: PreviewLine) bool {
    return a.op == b.op and
        a.old_line == b.old_line and
        a.new_line == b.new_line and
        std.mem.eql(u8, a.text, b.text);
}

const ProjectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []u8,
};

const BoundedDiffProjection = struct {
    lines: []ProjectedLine,
    additions: usize,
    deletions: usize,
    truncated: bool,

    pub fn deinit(self: BoundedDiffProjection, alloc: Allocator) void {
        for (self.lines) |line| mem_utils.free(alloc, line.text);
        mem_utils.free(alloc, self.lines);
    }
};

/// Immutable, borrowed review source for a prepared file mutation.
///
/// Unlike `FileChangePreview`, this never selects a fixed number of changed
/// rows. It borrows the already-frozen file contents and materializes only the
/// requested viewport.
pub const FileReview = struct {
    mode: union(enum) {
        computed: []DiffLine,
        fallback: FallbackReview,
        /// Complete semantic rows received from the prepared host review.
        /// The client materialization owns the array and every text slice.
        projected: []const ReviewLine,
    },
    additions: usize,
    deletions: usize,

    pub fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
    ) FileReviewError!FileReview {
        const old_marker = trailingNewlineMarker(old_text, new_text, true);
        const new_marker = trailingNewlineMarker(old_text, new_text, false);
        const old_line_count = try checkedAdd(
            countTextLines(old_text),
            @intFromBool(old_marker != null),
        );
        const new_line_count = try checkedAdd(
            countTextLines(new_text),
            @intFromBool(new_marker != null),
        );
        const indexed_lines = try checkedAdd(old_line_count, new_line_count);
        const matrix_cells = try checkedMul(
            try checkedAdd(old_line_count, 1),
            try checkedAdd(new_line_count, 1),
        );

        if (indexed_lines <= canonical_max_indexed_lines and
            matrix_cells <= canonical_max_matrix_cells)
        {
            const lines = try compute(alloc, old_text, new_text);
            var additions: usize = 0;
            var deletions: usize = 0;
            for (lines) |line| {
                switch (line.op) {
                    .equal => {},
                    .add => additions += 1,
                    .remove => deletions += 1,
                }
            }
            return .{
                .mode = .{ .computed = lines },
                .additions = additions,
                .deletions = deletions,
            };
        }

        const fallback = try FallbackReview.init(
            alloc,
            old_text,
            new_text,
            old_marker,
            new_marker,
        );
        return .{
            .mode = .{ .fallback = fallback },
            .additions = fallback.additions,
            .deletions = fallback.deletions,
        };
    }

    pub fn deinit(self: *FileReview, alloc: Allocator) void {
        switch (self.mode) {
            .computed => |lines| mem_utils.free(alloc, lines),
            .fallback => |fallback| {
                mem_utils.free(alloc, fallback.old_line_starts);
                mem_utils.free(alloc, fallback.new_line_starts);
            },
            .projected => {},
        }
        self.* = undefined;
    }

    pub fn rowCount(self: FileReview) usize {
        const changed = self.additions + self.deletions;
        if (changed == 0) return 1;
        return switch (self.mode) {
            .computed => |source| countComputedReviewRows(source),
            .fallback => |source| countFallbackReviewRows(source),
            .projected => |source| source.len,
        };
    }

    pub fn viewport(
        self: FileReview,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!ReviewViewport {
        const total_rows = self.rowCount();
        const start = @min(start_row, total_rows);
        const count = @min(max_rows, total_rows - start);
        const lines = try alloc.alloc(ReviewLine, count);
        errdefer mem_utils.free(alloc, lines);

        if (self.additions == 0 and self.deletions == 0) {
            if (count == 1) {
                lines[0] = .{ .op = .notice, .text = "No content changes" };
            }
            return .{ .lines = lines, .total_rows = total_rows };
        }

        switch (self.mode) {
            .computed => |source| fillComputedReviewViewport(lines, source, start),
            .fallback => |fallback| fillFallbackReviewViewport(lines, fallback, start),
            .projected => |source| @memcpy(lines, source[start..][0..count]),
        }
        return .{ .lines = lines, .total_rows = total_rows };
    }
};

test "materialized file review preserves complete semantic viewports" {
    const lines = [_]ReviewLine{
        .{ .op = .elision, .text = "", .elision_count = 495 },
        .{ .op = .context, .old_line = 500, .new_line = 500, .text = "unchanged" },
        .{ .op = .addition, .new_line = 501, .text = "new content" },
    };
    var review: FileReview = .{ .mode = .{ .projected = &lines }, .additions = 1, .deletions = 0 };
    defer review.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), review.rowCount());
    const first = try review.viewport(std.testing.allocator, 0, 1);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 495), first.lines[0].elision_count);
    const tail = try review.viewport(std.testing.allocator, 2, 20);
    defer tail.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), tail.lines.len);
    try std.testing.expectEqualStrings("new content", tail.lines[0].text);
    const past_end = try review.viewport(std.testing.allocator, 10, 2);
    defer past_end.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), past_end.lines.len);
}

const FileReviewError = error{
    OutOfMemory,
    ArithmeticOverflow,
};

pub const ReviewLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
    elision_count: usize = 0,
};

pub const ReviewViewport = struct {
    lines: []ReviewLine,
    total_rows: usize,

    pub fn deinit(self: ReviewViewport, alloc: Allocator) void {
        mem_utils.free(alloc, self.lines);
    }
};

const FallbackReview = struct {
    old_text: []const u8,
    new_text: []const u8,
    old_line_starts: []usize,
    new_line_starts: []usize,
    prefix_count: usize,
    suffix_count: usize,
    old_middle_count: usize,
    new_middle_count: usize,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    additions: usize,
    deletions: usize,

    fn init(
        alloc: Allocator,
        old_text: []const u8,
        new_text: []const u8,
        old_marker: ?[]const u8,
        new_marker: ?[]const u8,
    ) FileReviewError!FallbackReview {
        const old_line_starts = try indexLineStarts(alloc, old_text);
        errdefer mem_utils.free(alloc, old_line_starts);
        const new_line_starts = try indexLineStarts(alloc, new_text);
        errdefer mem_utils.free(alloc, new_line_starts);
        const old_normal_count = old_line_starts.len;
        const new_normal_count = new_line_starts.len;
        const comparable_count = @min(old_normal_count, new_normal_count);

        var prefix_count: usize = 0;
        while (prefix_count < comparable_count) {
            const old_line = indexedTextLine(old_text, old_line_starts, prefix_count);
            const new_line = indexedTextLine(new_text, new_line_starts, prefix_count);
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            prefix_count += 1;
        }

        var suffix_count: usize = 0;
        while (prefix_count + suffix_count < comparable_count) {
            const old_line = indexedTextLine(
                old_text,
                old_line_starts,
                old_normal_count - suffix_count - 1,
            );
            const new_line = indexedTextLine(
                new_text,
                new_line_starts,
                new_normal_count - suffix_count - 1,
            );
            if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
            suffix_count += 1;
        }

        const old_middle_count = old_normal_count - prefix_count - suffix_count;
        const new_middle_count = new_normal_count - prefix_count - suffix_count;
        return .{
            .old_text = old_text,
            .new_text = new_text,
            .old_line_starts = old_line_starts,
            .new_line_starts = new_line_starts,
            .prefix_count = prefix_count,
            .suffix_count = suffix_count,
            .old_middle_count = old_middle_count,
            .new_middle_count = new_middle_count,
            .old_marker = old_marker,
            .new_marker = new_marker,
            .additions = try checkedAdd(new_middle_count, @intFromBool(new_marker != null)),
            .deletions = try checkedAdd(old_middle_count, @intFromBool(old_marker != null)),
        };
    }
};

const review_context_lines: usize = 5;

const ReviewRowCounter = struct {
    count: usize = 0,

    fn append(self: *@This(), _: ReviewLine) void {
        self.count += 1;
    }

    fn isFull(_: @This()) bool {
        return false;
    }
};

const ReviewViewportWriter = struct {
    destination: []ReviewLine,
    start_row: usize,
    ordinal: usize = 0,
    written: usize = 0,

    fn append(self: *@This(), line: ReviewLine) void {
        appendReviewViewportLine(
            self.destination,
            &self.ordinal,
            &self.written,
            self.start_row,
            line,
        );
    }

    fn isFull(self: @This()) bool {
        return self.written == self.destination.len;
    }
};

fn countComputedReviewRows(source: []const DiffLine) usize {
    var counter = ReviewRowCounter{};
    visitComputedReviewRows(source, &counter);
    return counter.count;
}

fn countFallbackReviewRows(source: FallbackReview) usize {
    return equalRunRowCount(source.prefix_count) +
        source.deletions +
        source.additions +
        equalRunRowCount(source.suffix_count);
}

fn equalRunRowCount(count: usize) usize {
    return @min(count, review_context_lines) + @intFromBool(count > review_context_lines);
}

fn visitComputedReviewRows(source: []const DiffLine, visitor: anytype) void {
    var source_index: usize = 0;
    while (source_index < source.len) {
        const line = source[source_index];
        switch (line.op) {
            .equal => {
                const run_start = source_index;
                while (source_index < source.len and source[source_index].op == .equal) {
                    source_index += 1;
                }
                appendComputedEqualRun(source, run_start, source_index, visitor);
            },
            .add => {
                visitor.append(.{
                    .op = .addition,
                    .new_line = line.new_num,
                    .text = line.text,
                });
                source_index += 1;
            },
            .remove => {
                visitor.append(.{
                    .op = .deletion,
                    .old_line = line.old_num,
                    .text = line.text,
                });
                source_index += 1;
            },
        }
        if (visitor.isFull()) return;
    }
}

fn appendComputedEqualRun(
    source: []const DiffLine,
    run_start: usize,
    run_end: usize,
    visitor: anytype,
) void {
    if (run_start == 0) {
        const context_start = @max(run_start, run_end -| review_context_lines);
        appendEqualRunElision(visitor, context_start - run_start);
        appendComputedContextRange(source, context_start, run_end, visitor);
        return;
    }

    if (run_end == source.len) {
        const context_end = @min(run_end, run_start + review_context_lines);
        appendComputedContextRange(source, run_start, context_end, visitor);
        appendEqualRunElision(visitor, run_end - context_end);
        return;
    }

    const first_context_end = @min(run_end, run_start + review_context_lines);
    const last_context_start = @max(first_context_end, run_end -| review_context_lines);
    appendComputedContextRange(source, run_start, first_context_end, visitor);
    appendEqualRunElision(visitor, last_context_start - first_context_end);
    appendComputedContextRange(source, last_context_start, run_end, visitor);
}

fn appendComputedContextRange(
    source: []const DiffLine,
    start: usize,
    end: usize,
    visitor: anytype,
) void {
    for (source[start..end]) |line| {
        std.debug.assert(line.op == .equal);
        visitor.append(.{
            .op = .context,
            .old_line = line.old_num,
            .new_line = line.new_num,
            .text = line.text,
        });
    }
}

fn appendEqualRunElision(visitor: anytype, count: usize) void {
    if (count == 0) return;
    visitor.append(.{
        .op = .elision,
        .text = "",
        .elision_count = count,
    });
}

fn fillComputedReviewViewport(
    destination: []ReviewLine,
    source: []const DiffLine,
    start_row: usize,
) void {
    if (destination.len == 0) return;

    var writer = ReviewViewportWriter{
        .destination = destination,
        .start_row = start_row,
    };
    visitComputedReviewRows(source, &writer);
    std.debug.assert(writer.written == destination.len);
}

fn fillFallbackReviewViewport(
    destination: []ReviewLine,
    source: FallbackReview,
    start_row: usize,
) void {
    for (destination, 0..) |*line, offset| {
        line.* = fallbackReviewLineAt(source, start_row + offset);
    }
}

fn fallbackReviewLineAt(source: FallbackReview, ordinal: usize) ReviewLine {
    var section_start: usize = 0;
    const prefix_context_count = @min(source.prefix_count, review_context_lines);
    const prefix_elision_count = source.prefix_count - prefix_context_count;
    if (prefix_elision_count > 0) {
        if (ordinal == section_start) {
            return .{
                .op = .elision,
                .text = "",
                .elision_count = prefix_elision_count,
            };
        }
        section_start += 1;
    }

    if (ordinal < section_start + prefix_context_count) {
        const line_index = prefix_elision_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(line.number),
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += prefix_context_count;

    if (ordinal < section_start + source.old_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.old_text, source.old_line_starts, line_index);
        return .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.old_middle_count;

    if (ordinal < section_start + source.new_middle_count) {
        const line_index = source.prefix_count + ordinal - section_start;
        const line = indexedTextLine(source.new_text, source.new_line_starts, line_index);
        return .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        };
    }
    section_start += source.new_middle_count;

    if (source.old_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .deletion,
                .old_line = projectedLineNumber(source.old_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }
    if (source.new_marker) |marker| {
        if (ordinal == section_start) {
            return .{
                .op = .addition,
                .new_line = projectedLineNumber(source.new_line_starts.len + 1),
                .text = marker,
            };
        }
        section_start += 1;
    }

    const suffix_context_count = @min(source.suffix_count, review_context_lines);
    if (ordinal < section_start + suffix_context_count) {
        const suffix_offset = ordinal - section_start;
        const old_line_index = source.prefix_count + source.old_middle_count + suffix_offset;
        const new_line_index = source.prefix_count + source.new_middle_count + suffix_offset;
        const old_line = indexedTextLine(source.old_text, source.old_line_starts, old_line_index);
        const new_line = indexedTextLine(source.new_text, source.new_line_starts, new_line_index);
        return .{
            .op = .context,
            .old_line = projectedLineNumber(old_line.number),
            .new_line = projectedLineNumber(new_line.number),
            .text = old_line.text,
        };
    }
    section_start += suffix_context_count;

    const suffix_elision_count = source.suffix_count - suffix_context_count;
    if (suffix_elision_count > 0 and ordinal == section_start) {
        return .{
            .op = .elision,
            .text = "",
            .elision_count = suffix_elision_count,
        };
    }
    unreachable;
}

fn appendReviewViewportLine(
    destination: []ReviewLine,
    ordinal: *usize,
    written: *usize,
    start_row: usize,
    line: ReviewLine,
) void {
    if (ordinal.* >= start_row and written.* < destination.len) {
        destination[written.*] = line;
        written.* += 1;
    }
    ordinal.* += 1;
}

const BoundedPreviewError = error{
    OutOfMemory,
    InvalidPreviewOptions,
    PreviewBudgetExceeded,
    ArithmeticOverflow,
};

pub const FormatStyles = struct {
    locale: i18n.Locale = .en,
    added_fg: []const u8 = "\x1b[38;5;252m",
    removed_fg: []const u8 = "\x1b[38;5;252m",
    context_fg: []const u8 = "\x1b[38;5;245m",
    // Optional accent for the line number and +/- sign only. Empty means the
    // marker stays in the line color (fully monochrome, the historical look).
    added_marker_fg: []const u8 = "",
    removed_marker_fg: []const u8 = "",
    reset: []const u8 = "\x1b[0m",
};

pub fn compute(alloc: Allocator, old_text: []const u8, new_text: []const u8) ![]DiffLine {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var new_lines: std.ArrayList([]const u8) = .empty;
    defer new_lines.deinit(alloc);

    try appendLines(alloc, &old_lines, old_text);
    try appendLines(alloc, &new_lines, new_text);
    try appendTrailingNewlineMarker(alloc, &old_lines, &new_lines, old_text, new_text);

    // Intern lines so each of the O(n*m) LCS cells compares two integers
    // instead of two byte strings. Equal ids are exactly equal lines.
    const old_ids = try alloc.alloc(u32, old_lines.items.len);
    defer mem_utils.free(alloc, old_ids);
    const new_ids = try alloc.alloc(u32, new_lines.items.len);
    defer mem_utils.free(alloc, new_ids);
    {
        var interned: std.StringHashMapUnmanaged(u32) = .empty;
        defer interned.deinit(alloc);
        for ([_][]const []const u8{ old_lines.items, new_lines.items }, [_][]u32{ old_ids, new_ids }) |lines, ids| {
            for (lines, ids) |line, *id| {
                const entry = try interned.getOrPut(alloc, line);
                if (!entry.found_existing) entry.value_ptr.* = interned.count() - 1;
                id.* = entry.value_ptr.*;
            }
        }
    }

    const old_len = old_ids.len;
    const new_len = new_ids.len;
    const stride = new_len + 1;

    const table = try alloc.alloc(u32, (old_len + 1) * stride);
    defer mem_utils.free(alloc, table);
    @memset(table, 0);

    var old_index: usize = 1;
    while (old_index <= old_len) : (old_index += 1) {
        var new_index: usize = 1;
        while (new_index <= new_len) : (new_index += 1) {
            if (old_ids[old_index - 1] == new_ids[new_index - 1]) {
                table[old_index * stride + new_index] = table[(old_index - 1) * stride + new_index - 1] + 1;
            } else {
                const left = table[old_index * stride + new_index - 1];
                const up = table[(old_index - 1) * stride + new_index];
                table[old_index * stride + new_index] = @max(left, up);
            }
        }
    }

    var result: std.ArrayList(DiffLine) = .empty;
    errdefer result.deinit(alloc);

    var old_cursor = old_len;
    var new_cursor = new_len;
    while (old_cursor > 0 or new_cursor > 0) {
        if (old_cursor > 0 and new_cursor > 0 and old_ids[old_cursor - 1] == new_ids[new_cursor - 1]) {
            try result.append(alloc, .{
                .op = .equal,
                .old_num = @intCast(old_cursor),
                .new_num = @intCast(new_cursor),
                .text = old_lines.items[old_cursor - 1],
            });
            old_cursor -= 1;
            new_cursor -= 1;
        } else if (new_cursor > 0 and (old_cursor == 0 or table[old_cursor * stride + new_cursor - 1] >= table[(old_cursor - 1) * stride + new_cursor])) {
            try result.append(alloc, .{
                .op = .add,
                .new_num = @intCast(new_cursor),
                .text = new_lines.items[new_cursor - 1],
            });
            new_cursor -= 1;
        } else {
            try result.append(alloc, .{
                .op = .remove,
                .old_num = @intCast(old_cursor),
                .text = old_lines.items[old_cursor - 1],
            });
            old_cursor -= 1;
        }
    }

    std.mem.reverse(DiffLine, result.items);
    return result.toOwnedSlice(alloc);
}

pub fn buildBoundedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    try validatePreviewOptions(options);

    const old_marker = trailingNewlineMarker(old_text, new_text, true);
    const new_marker = trailingNewlineMarker(old_text, new_text, false);
    const old_line_count = try checkedAdd(countTextLines(old_text), @intFromBool(old_marker != null));
    const new_line_count = try checkedAdd(countTextLines(new_text), @intFromBool(new_marker != null));
    if (try previewUsesCompute(old_line_count, new_line_count, options)) {
        return buildComputedPreview(alloc, old_text, new_text, options);
    }
    return buildFallbackPreview(
        alloc,
        old_text,
        new_text,
        old_marker,
        new_marker,
        options,
    );
}

const FileChangeFullView = struct {
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
};

pub fn formatFileChangePayload(
    alloc: Allocator,
    full_alloc: Allocator,
    preview: FileChangePreview,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !DiffEntryPayload {
    const additions = std.math.cast(u32, preview.additions) orelse
        return error.DiffStatOverflow;
    const deletions = std.math.cast(u32, preview.deletions) orelse
        return error.DiffStatOverflow;
    const formatted_preview = try formatFileChangePreview(alloc, preview, styles);
    errdefer mem_utils.free(alloc, formatted_preview);
    const full = formatFileChangeFullDiff(
        full_alloc,
        previous_content,
        full_view,
        styles,
    ) catch |err| blk: {
        telemetry.log(
            .warn,
            "tool",
            .{},
            "committed file full diff formatting unavailable err={s}",
            .{@errorName(err)},
        );
        break :blk null;
    };
    return .{
        .preview = formatted_preview,
        .additions = additions,
        .deletions = deletions,
        .full = full,
    };
}

pub fn formatPersistedFileChangePayload(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
    styles: FormatStyles,
) !DiffEntryPayload {
    const lines = try alloc.alloc(PreviewLine, presentation.lines.len);
    defer mem_utils.free(alloc, lines);
    for (presentation.lines, 0..) |line, index| {
        lines[index] = .{
            .op = switch (line.kind) {
                .context => .context,
                .addition => .addition,
                .deletion => .deletion,
                .elision => .elision,
                .notice => .notice,
            },
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = line.text,
        };
    }
    const full_view = if (presentation.after_content) |after_content| if (presentation.lifecycle_id) |lifecycle_id|
        FileChangeFullView{
            .after_content = after_content,
            .lifecycle_id = lifecycle_id,
        }
    else
        null else null;
    return formatFileChangePayload(
        alloc,
        alloc,
        .{
            .path = presentation.path,
            .lines = lines,
            .additions = presentation.additions,
            .deletions = presentation.deletions,
            .truncated = presentation.truncated,
        },
        presentation.previous_content,
        full_view,
        styles,
    );
}

pub fn formatFileChangeFullDiff(
    alloc: Allocator,
    previous_content: ?[]const u8,
    full_view: ?FileChangeFullView,
    styles: FormatStyles,
) !?FullDiff {
    const snapshot = full_view orelse return null;
    var review = try FileReview.init(
        alloc,
        previous_content orelse "",
        snapshot.after_content,
    );
    defer review.deinit(alloc);
    var viewport = try review.viewport(alloc, 0, review.rowCount());
    defer viewport.deinit(alloc);

    const content = try formatFileChangeReviewLines(alloc, viewport.lines, styles);
    errdefer mem_utils.free(alloc, content);
    const call_id = try mem_utils.dupe(alloc, snapshot.lifecycle_id.call_id);
    errdefer mem_utils.free(alloc, call_id);
    return .{
        .content = content,
        .lifecycle_id = .{
            .turn_id = snapshot.lifecycle_id.turn_id,
            .call_id = call_id,
        },
    };
}

/// Display text for a typed preview row. Source lines stay byte-identical;
/// generated text borrows `buf` or the locale catalog, never the canonical data.
pub fn previewLineText(
    buf: []u8,
    preview: FileChangePreview,
    line: PreviewLine,
    locale: i18n.Locale,
) std.fmt.BufPrintError![]const u8 {
    if (line.op == .notice) return if (locale == .en) line.text else i18n.output.text(locale, .activity_diff_no_changes);
    if (line.op != .elision or locale == .en) return line.text;
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    for (preview.lines) |retained| switch (retained.op) {
        .addition => retained_additions += 1,
        .deletion => retained_deletions += 1,
        else => {},
    };
    const added = preview.additions -| retained_additions;
    const removed = preview.deletions -| retained_deletions;
    // A fixed writer can fail only when the caller's buffer is exhausted.
    return (if (added > 0 and removed > 0)
        i18n.output.bufPrint(buf, locale, .activity_diff_omitted_both, .{ added, removed })
    else if (added > 0)
        i18n.output.bufPrint(buf, locale, .activity_diff_omitted_added, .{added})
    else
        i18n.output.bufPrint(buf, locale, .activity_diff_omitted_removed, .{removed})) catch return error.NoSpaceLeft;
}

/// Display text for a typed review row. The returned slice borrows `buf`,
/// the locale catalog, or the unchanged source line.
pub fn reviewLineText(buf: []u8, line: ReviewLine, locale: i18n.Locale) std.fmt.BufPrintError![]const u8 {
    return switch (line.op) {
        .notice => if (locale == .en) line.text else i18n.output.text(locale, .activity_diff_no_content_changes),
        .elision => i18n.output.bufPrint(buf, locale, .activity_diff_unchanged, .{line.elision_count}) catch return error.NoSpaceLeft,
        .addition, .deletion, .context => line.text,
    };
}

fn formatFileChangeReviewLines(
    alloc: Allocator,
    lines: []const ReviewLine,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (lines) |line| {
        var elision_text: [64]u8 = undefined;
        const text = try reviewLineText(&elision_text, line, styles.locale);
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = text,
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

pub fn formatFileChangePreview(
    alloc: Allocator,
    preview: FileChangePreview,
    styles: FormatStyles,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var max_line_number: u32 = 1;
    for (preview.lines) |line| {
        const line_number = line.new_line orelse line.old_line orelse continue;
        max_line_number = @max(max_line_number, line_number);
    }
    const gutter_width = decimalDigits(max_line_number);

    for (preview.lines) |line| {
        var elision_buf: [96]u8 = undefined;
        const text = try previewLineText(&elision_buf, preview, line, styles.locale);
        try appendDiffRenderLine(alloc, &out, .{
            .op = line.op,
            .line_number = line.new_line orelse line.old_line,
            .gutter_width = gutter_width,
            .text = text,
        }, styles);
    }

    return out.toOwnedSlice(alloc);
}

const DiffRenderLine = struct {
    op: PreviewOp,
    line_number: ?u32,
    gutter_width: usize,
    text: []const u8,
};

fn appendDiffRenderLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line: DiffRenderLine,
    styles: FormatStyles,
) !void {
    const line_style = previewLineStyle(line.op, styles);
    const marker_style = previewMarkerStyle(line.op, styles);
    const accent = marker_style.len != 0;

    try out.appendSlice(alloc, line_style);
    try out.appendSlice(alloc, "  │ ");
    // The number and sign carry the accent; the text falls back to the line
    // color so only the marker is colored.
    if (accent) try out.appendSlice(alloc, marker_style);
    try appendDiffLineNumber(alloc, out, line.line_number, line.gutter_width);
    try out.append(alloc, ' ');
    try out.append(alloc, previewLineSign(line.op));
    if (accent) try out.appendSlice(alloc, line_style);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, line.text);
    try out.appendSlice(alloc, styles.reset);
    try out.append(alloc, '\n');
}

fn previewLineStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_fg,
        .deletion => styles.removed_fg,
        .context, .elision, .notice => styles.context_fg,
    };
}

fn previewMarkerStyle(op: PreviewOp, styles: FormatStyles) []const u8 {
    return switch (op) {
        .addition => styles.added_marker_fg,
        .deletion => styles.removed_marker_fg,
        .context, .elision, .notice => "",
    };
}

fn previewLineSign(op: PreviewOp) u8 {
    return switch (op) {
        .addition => '+',
        .deletion => '-',
        .context, .elision, .notice => ' ',
    };
}

fn appendDiffLineNumber(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    line_number: ?u32,
    width: usize,
) !void {
    var number_buffer: [10]u8 = undefined;
    const number = if (line_number) |value|
        try std.fmt.bufPrint(&number_buffer, "{d}", .{value})
    else
        "";
    try out.appendNTimes(alloc, ' ', width - number.len);
    try out.appendSlice(alloc, number);
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) remaining /= 10;
    return digits;
}

const canonical_max_indexed_lines: usize = 16_384;
const canonical_max_matrix_cells: usize = 1_000_000;

const SelectedLine = struct {
    op: PreviewOp,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

const SelectionPlan = struct {
    output_count: usize,
    head_count: usize,
    tail_count: usize,
    truncated: bool,
};

const TextLine = struct {
    number: usize,
    text: []const u8,
};

const ForwardLineIterator = struct {
    text: []const u8,
    cursor: usize = 0,
    next_number: usize = 1,

    fn next(self: *ForwardLineIterator) ?TextLine {
        if (self.cursor >= self.text.len) return null;

        const start = self.cursor;
        const newline = std.mem.indexOfScalarPos(u8, self.text, start, '\n');
        const end = newline orelse self.text.len;
        self.cursor = if (newline) |index| index + 1 else self.text.len;

        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..end],
        };
        self.next_number +|= 1;
        return result;
    }
};

const ReverseLineIterator = struct {
    text: []const u8,
    end: usize,
    next_number: usize,

    fn init(text: []const u8, line_count: usize) ReverseLineIterator {
        return .{
            .text = text,
            .end = text.len,
            .next_number = line_count,
        };
    }

    fn next(self: *ReverseLineIterator) ?TextLine {
        if (self.end == 0) return null;

        const logical_end = if (self.text[self.end - 1] == '\n') self.end - 1 else self.end;
        var start = logical_end;
        while (start > 0 and self.text[start - 1] != '\n') start -= 1;
        const result = TextLine{
            .number = self.next_number,
            .text = self.text[start..logical_end],
        };
        self.end = start;
        self.next_number -= 1;
        return result;
    }
};

fn validatePreviewOptions(options: PreviewOptions) BoundedPreviewError!void {
    if (options.max_lines == 0 or options.max_lines > max_preview_lines or
        options.max_indexed_lines == 0 or options.max_indexed_lines > canonical_max_indexed_lines or
        options.max_matrix_cells == 0 or options.max_matrix_cells > canonical_max_matrix_cells or
        options.max_encoded_line_bytes == 0 or options.max_encoded_line_bytes > max_encoded_line_bytes or
        options.max_encoded_preview_bytes == 0 or options.max_encoded_preview_bytes > max_encoded_preview_bytes)
    {
        return error.InvalidPreviewOptions;
    }
}

fn previewUsesCompute(
    old_line_count: usize,
    new_line_count: usize,
    options: PreviewOptions,
) BoundedPreviewError!bool {
    try validatePreviewOptions(options);

    const indexed_lines = try checkedAdd(old_line_count, new_line_count);
    if (indexed_lines > options.max_indexed_lines) return false;
    return try checkedMul(
        try checkedAdd(old_line_count, 1),
        try checkedAdd(new_line_count, 1),
    ) <= options.max_matrix_cells;
}

fn buildComputedPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const full_diff = compute(alloc, old_text, new_text) catch
        return error.OutOfMemory;
    defer mem_utils.free(alloc, full_diff);

    var additions: usize = 0;
    var deletions: usize = 0;
    for (full_diff) |line| {
        switch (line.op) {
            .equal => {},
            .add => additions = try checkedAdd(additions, 1),
            .remove => deletions = try checkedAdd(deletions, 1),
        }
    }

    const total_changed = try checkedAdd(additions, deletions);
    var selected: [max_preview_lines]SelectedLine = undefined;
    const selection = selectComputedLines(
        full_diff,
        total_changed,
        options.max_lines,
        &selected,
    );

    return materializeProjection(
        alloc,
        selected[0..selection.output_count],
        additions,
        deletions,
        selection.truncated,
        options,
    );
}

const ComputedSelection = struct {
    output_count: usize,
    truncated: bool,
};

fn selectComputedLines(
    full_diff: []const DiffLine,
    total_changed: usize,
    max_lines: usize,
    selected: *[max_preview_lines]SelectedLine,
) ComputedSelection {
    if (total_changed == 0) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
        return .{ .output_count = 1, .truncated = false };
    }
    if (total_changed > max_lines) {
        const plan = selectionPlan(total_changed, max_lines);
        initializeSelection(selected, plan);
        var ordinal: usize = 0;
        for (full_diff) |line| {
            const projected = selectedLineFromDiff(line) orelse continue;
            retainSelected(
                selected,
                ordinal,
                total_changed,
                plan,
                projected,
            );
            ordinal += 1;
        }
        return .{
            .output_count = plan.output_count,
            .truncated = true,
        };
    }

    var first_changed: ?usize = null;
    var last_changed: usize = 0;
    var hunk_count: usize = 0;
    var in_hunk = false;
    for (full_diff, 0..) |line, index| {
        if (line.op == .equal) {
            in_hunk = false;
            continue;
        }
        if (!in_hunk) {
            hunk_count += 1;
            in_hunk = true;
        }
        if (first_changed == null) first_changed = index;
        last_changed = index;
    }

    const first = first_changed.?;
    const before = if (first > 0 and full_diff[first - 1].op == .equal)
        first - 1
    else
        null;
    const after = if (last_changed + 1 < full_diff.len and
        full_diff[last_changed + 1].op == .equal)
        last_changed + 1
    else
        null;
    const context_slots = max_lines - total_changed;
    const include_both = hunk_count == 1 and
        before != null and
        after != null and
        context_slots >= 2;
    const include_before = include_both or
        (hunk_count == 1 and
            before != null and
            after == null and
            context_slots >= 1);
    const include_after = include_both or
        (hunk_count == 1 and
            before == null and
            after != null and
            context_slots >= 1);

    var output_count: usize = 0;
    if (include_before) {
        selected[output_count] = selectedContextLine(
            full_diff[before.?],
        );
        output_count += 1;
    }
    for (full_diff) |line| {
        const projected = selectedLineFromDiff(line) orelse continue;
        selected[output_count] = projected;
        output_count += 1;
    }
    if (include_after) {
        selected[output_count] = selectedContextLine(
            full_diff[after.?],
        );
        output_count += 1;
    }
    return .{ .output_count = output_count, .truncated = false };
}

fn selectedLineFromDiff(line: DiffLine) ?SelectedLine {
    return switch (line.op) {
        .equal => null,
        .add => .{
            .op = .addition,
            .new_line = line.new_num,
            .text = line.text,
        },
        .remove => .{
            .op = .deletion,
            .old_line = line.old_num,
            .text = line.text,
        },
    };
}

fn selectedContextLine(line: DiffLine) SelectedLine {
    std.debug.assert(line.op == .equal);
    return .{
        .op = .context,
        .old_line = line.old_num,
        .new_line = line.new_num,
        .text = line.text,
    };
}

fn buildFallbackPreview(
    alloc: Allocator,
    old_text: []const u8,
    new_text: []const u8,
    old_marker: ?[]const u8,
    new_marker: ?[]const u8,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    const old_normal_count = countTextLines(old_text);
    const new_normal_count = countTextLines(new_text);
    const comparable_count = @min(old_normal_count, new_normal_count);

    var prefix_count: usize = 0;
    var old_forward = ForwardLineIterator{ .text = old_text };
    var new_forward = ForwardLineIterator{ .text = new_text };
    while (prefix_count < comparable_count) {
        const old_line = old_forward.next().?;
        const new_line = new_forward.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        prefix_count += 1;
    }

    var suffix_count: usize = 0;
    var old_reverse = ReverseLineIterator.init(old_text, old_normal_count);
    var new_reverse = ReverseLineIterator.init(new_text, new_normal_count);
    while (prefix_count + suffix_count < comparable_count) {
        const old_line = old_reverse.next().?;
        const new_line = new_reverse.next().?;
        if (!std.mem.eql(u8, old_line.text, new_line.text)) break;
        suffix_count += 1;
    }

    const old_middle_count = old_normal_count - prefix_count - suffix_count;
    const new_middle_count = new_normal_count - prefix_count - suffix_count;
    const deletions = try checkedAdd(old_middle_count, @intFromBool(old_marker != null));
    const additions = try checkedAdd(new_middle_count, @intFromBool(new_marker != null));
    const total_changed = try checkedAdd(additions, deletions);
    const plan = selectionPlan(total_changed, options.max_lines);
    var selected: [max_preview_lines]SelectedLine = undefined;
    initializeSelection(&selected, plan);

    var ordinal: usize = 0;
    old_forward = .{ .text = old_text };
    for (0..prefix_count) |_| _ = old_forward.next();
    for (0..old_middle_count) |_| {
        const line = old_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    new_forward = .{ .text = new_text };
    for (0..prefix_count) |_| _ = new_forward.next();
    for (0..new_middle_count) |_| {
        const line = new_forward.next().?;
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(line.number),
            .text = line.text,
        });
        ordinal += 1;
    }

    if (old_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .deletion,
            .old_line = projectedLineNumber(try checkedAdd(old_normal_count, 1)),
            .text = marker,
        });
        ordinal += 1;
    }
    if (new_marker) |marker| {
        retainSelected(&selected, ordinal, total_changed, plan, .{
            .op = .addition,
            .new_line = projectedLineNumber(try checkedAdd(new_normal_count, 1)),
            .text = marker,
        });
    }

    return materializeProjection(
        alloc,
        selected[0..plan.output_count],
        additions,
        deletions,
        plan.truncated,
        options,
    );
}

fn materializeProjection(
    alloc: Allocator,
    selected: []const SelectedLine,
    additions: usize,
    deletions: usize,
    initially_truncated: bool,
    options: PreviewOptions,
) BoundedPreviewError!BoundedDiffProjection {
    if (selected.len > options.max_lines) return error.PreviewBudgetExceeded;

    const lines = try alloc.alloc(ProjectedLine, selected.len);
    errdefer mem_utils.free(alloc, lines);

    var initialized: usize = 0;
    errdefer for (lines[0..initialized]) |line| mem_utils.free(alloc, line.text);

    var encoded_bytes: usize = 0;
    var truncated = initially_truncated;
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    for (selected) |source| {
        retained_additions += @intFromBool(source.op == .addition);
        retained_deletions += @intFromBool(source.op == .deletion);
    }
    const omitted_additions = additions - retained_additions;
    const omitted_deletions = deletions - retained_deletions;
    for (selected, 0..) |source, index| {
        const remaining = options.max_encoded_preview_bytes - encoded_bytes;
        const row_limit = @min(options.max_encoded_line_bytes, remaining);
        var elision_buffer: [64]u8 = undefined;
        const source_text = if (source.op == .elision)
            formatElisionText(
                &elision_buffer,
                omitted_additions,
                omitted_deletions,
            )
        else
            source.text;
        const encoded = try text_utils.encodeTerminalSafe(
            alloc,
            source_text,
            row_limit,
        );
        lines[index] = .{
            .op = source.op,
            .old_line = source.old_line,
            .new_line = source.new_line,
            .text = encoded.bytes,
        };
        initialized += 1;
        encoded_bytes += encoded.bytes.len;
        truncated = truncated or encoded.truncated;
    }

    return .{
        .lines = lines,
        .additions = additions,
        .deletions = deletions,
        .truncated = truncated,
    };
}

fn selectionPlan(total_changed: usize, max_lines: usize) SelectionPlan {
    if (total_changed == 0) {
        return .{
            .output_count = 1,
            .head_count = 0,
            .tail_count = 0,
            .truncated = false,
        };
    }
    if (total_changed <= max_lines) {
        return .{
            .output_count = total_changed,
            .head_count = total_changed,
            .tail_count = 0,
            .truncated = false,
        };
    }

    const retained_lines = max_lines - 1;
    const head_count = (retained_lines + 1) / 2;
    return .{
        .output_count = max_lines,
        .head_count = head_count,
        .tail_count = retained_lines - head_count,
        .truncated = true,
    };
}

fn initializeSelection(
    selected: *[max_preview_lines]SelectedLine,
    plan: SelectionPlan,
) void {
    if (plan.output_count == 1 and plan.head_count == 0 and !plan.truncated) {
        selected[0] = .{ .op = .notice, .text = "No changes" };
    } else if (plan.truncated) {
        selected[plan.head_count] = .{ .op = .elision, .text = "" };
    }
}

fn formatElisionText(
    buffer: *[64]u8,
    omitted_additions: usize,
    omitted_deletions: usize,
) []const u8 {
    std.debug.assert(omitted_additions > 0 or omitted_deletions > 0);
    var end: usize = 0;

    if (omitted_additions > 0 and omitted_deletions > 0) {
        const prefix = "⋯ +";
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted_additions, 10, .lower, .{});

        const separator = " -";
        @memcpy(buffer[end..][0..separator.len], separator);
        end += separator.len;
        end += std.fmt.printInt(buffer[end..], omitted_deletions, 10, .lower, .{});
    } else {
        const prefix = if (omitted_additions > 0) "⋯ +" else "⋯ -";
        const omitted = if (omitted_additions > 0) omitted_additions else omitted_deletions;
        @memcpy(buffer[end..][0..prefix.len], prefix);
        end += prefix.len;
        end += std.fmt.printInt(buffer[end..], omitted, 10, .lower, .{});
    }

    const suffix = " omitted";
    @memcpy(buffer[end..][0..suffix.len], suffix);
    end += suffix.len;
    return buffer[0..end];
}

fn selectionSlot(
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
) ?usize {
    if (!plan.truncated) return ordinal;
    if (ordinal < plan.head_count) return ordinal;

    const tail_start = total_changed - plan.tail_count;
    if (ordinal >= tail_start) {
        return plan.head_count + 1 + ordinal - tail_start;
    }
    return null;
}

fn retainSelected(
    selected: *[max_preview_lines]SelectedLine,
    ordinal: usize,
    total_changed: usize,
    plan: SelectionPlan,
    line: SelectedLine,
) void {
    if (selectionSlot(ordinal, total_changed, plan)) |slot| {
        selected[slot] = line;
    }
}

fn countTextLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 0;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    if (text[text.len - 1] != '\n') count += 1;
    return count;
}

fn indexLineStarts(alloc: Allocator, text: []const u8) Allocator.Error![]usize {
    const starts = try alloc.alloc(usize, countTextLines(text));
    var cursor: usize = 0;
    for (starts) |*start| {
        start.* = cursor;
        cursor = if (std.mem.indexOfScalarPos(u8, text, cursor, '\n')) |newline|
            newline + 1
        else
            text.len;
    }
    return starts;
}

fn indexedTextLine(text: []const u8, starts: []const usize, index: usize) TextLine {
    const start = starts[index];
    const end = if (index + 1 < starts.len)
        starts[index + 1] - 1
    else if (text.len > 0 and text[text.len - 1] == '\n')
        text.len - 1
    else
        text.len;
    return .{
        .number = index + 1,
        .text = text[start..end],
    };
}

fn trailingNewlineMarker(
    old_text: []const u8,
    new_text: []const u8,
    old_side: bool,
) ?[]const u8 {
    if (old_text.len == 0 or new_text.len == 0) return null;
    const old_has_trailing_newline = std.mem.endsWith(u8, old_text, "\n");
    const new_has_trailing_newline = std.mem.endsWith(u8, new_text, "\n");
    if (old_has_trailing_newline == new_has_trailing_newline) return null;
    if (old_side and old_has_trailing_newline) return trailing_newline_removed_marker;
    if (!old_side and new_has_trailing_newline) return trailing_newline_added_marker;
    return null;
}

fn checkedAdd(a: usize, b: usize) error{ArithmeticOverflow}!usize {
    return std.math.add(usize, a, b) catch error.ArithmeticOverflow;
}

fn checkedMul(a: usize, b: usize) error{ArithmeticOverflow}!usize {
    return std.math.mul(usize, a, b) catch error.ArithmeticOverflow;
}

fn projectedLineNumber(number: usize) ?u32 {
    if (number > std.math.maxInt(u32)) return null;
    return @intCast(number);
}

fn appendLines(alloc: Allocator, lines: *std.ArrayList([]const u8), text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            try lines.append(alloc, text[start..index]);
            start = index + 1;
        }
    }
    if (start < text.len) {
        try lines.append(alloc, text[start..]);
    }
}

fn appendTrailingNewlineMarker(
    alloc: Allocator,
    old_lines: *std.ArrayList([]const u8),
    new_lines: *std.ArrayList([]const u8),
    old_text: []const u8,
    new_text: []const u8,
) !void {
    if (trailingNewlineMarker(old_text, new_text, true)) |marker| try old_lines.append(alloc, marker);
    if (trailingNewlineMarker(old_text, new_text, false)) |marker| try new_lines.append(alloc, marker);
}

test "compute preserves edit ordering text and both line number spaces" {
    const cases = [_]struct { old: []const u8, new: []const u8, lines: []const DiffLine }{
        .{ .old = "a\nb\nc\n", .new = "a\nb\nc\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .equal, .old_num = 2, .new_num = 2, .text = "b" },
            .{ .op = .equal, .old_num = 3, .new_num = 3, .text = "c" },
        } },
        .{ .old = "a\nb\n", .new = "a\nX\nb\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .add, .new_num = 2, .text = "X" },
            .{ .op = .equal, .old_num = 2, .new_num = 3, .text = "b" },
        } },
        .{ .old = "a\nb\nc\n", .new = "a\nc\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .remove, .old_num = 2, .text = "b" },
            .{ .op = .equal, .old_num = 3, .new_num = 2, .text = "c" },
        } },
        .{ .old = "a\nold\nc\n", .new = "a\nnew\nc\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .remove, .old_num = 2, .text = "old" },
            .{ .op = .add, .new_num = 2, .text = "new" },
            .{ .op = .equal, .old_num = 3, .new_num = 3, .text = "c" },
        } },
        .{ .old = "", .new = "first\nsecond\n", .lines = &.{
            .{ .op = .add, .new_num = 1, .text = "first" },
            .{ .op = .add, .new_num = 2, .text = "second" },
        } },
        .{ .old = "a\nb\nc\n", .new = "a\nX\nb\nc\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .add, .new_num = 2, .text = "X" },
            .{ .op = .equal, .old_num = 2, .new_num = 3, .text = "b" },
            .{ .op = .equal, .old_num = 3, .new_num = 4, .text = "c" },
        } },
        // A trailing-newline-only change is a visible marker row, never an equal line.
        .{ .old = "a\n", .new = "a", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .remove, .old_num = 2, .text = trailing_newline_removed_marker },
        } },
        .{ .old = "a", .new = "a\n", .lines = &.{
            .{ .op = .equal, .old_num = 1, .new_num = 1, .text = "a" },
            .{ .op = .add, .new_num = 2, .text = trailing_newline_added_marker },
        } },
    };
    for (cases) |case| {
        const diff = try compute(std.testing.allocator, case.old, case.new);
        defer std.testing.allocator.free(diff);
        try std.testing.expectEqual(case.lines.len, diff.len);
        for (case.lines, diff) |expected, actual| {
            try std.testing.expectEqual(expected.op, actual.op);
            try std.testing.expectEqual(expected.old_num, actual.old_num);
            try std.testing.expectEqual(expected.new_num, actual.new_num);
            try std.testing.expectEqualStrings(expected.text, actual.text);
        }
    }
}

test "buildBoundedPreview preserves admitted compute ordering and line numbers" {
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
    }{
        .{
            .old_text = "a\nb\na\n",
            .new_text = "a\na\nb\n",
        },
        .{
            .old_text = "line\n",
            .new_text = "line",
        },
    };

    for (cases) |case| {
        const full_diff = try compute(std.testing.allocator, case.old_text, case.new_text);
        defer std.testing.allocator.free(full_diff);
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{},
        );
        defer preview.deinit(std.testing.allocator);

        var additions: usize = 0;
        var deletions: usize = 0;
        for (full_diff) |line| {
            additions += @intFromBool(line.op == .add);
            deletions += @intFromBool(line.op == .remove);
        }
        try std.testing.expectEqual(additions, preview.additions);
        try std.testing.expectEqual(deletions, preview.deletions);

        var projected_index: usize = 0;
        for (full_diff) |line| {
            if (line.op == .equal) continue;
            while (preview.lines[projected_index].op == .context) {
                projected_index += 1;
            }
            const projected = preview.lines[projected_index];
            try std.testing.expectEqual(
                switch (line.op) {
                    .equal => unreachable,
                    .add => PreviewOp.addition,
                    .remove => PreviewOp.deletion,
                },
                projected.op,
            );
            try std.testing.expectEqual(line.old_num, projected.old_line);
            try std.testing.expectEqual(line.new_num, projected.new_line);
            try std.testing.expectEqualStrings(line.text, projected.text);
            projected_index += 1;
        }
        while (projected_index < preview.lines.len) : (projected_index += 1) {
            try std.testing.expectEqual(
                PreviewOp.context,
                preview.lines[projected_index].op,
            );
        }
    }
}

test "buildBoundedPreview includes symmetric context for one exact hunk" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "alpha\nbefore\nomega\n",
        "alpha\nafter\nomega\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), preview.lines.len);
    try std.testing.expectEqual(PreviewOp.context, preview.lines[0].op);
    try std.testing.expectEqual(@as(?u32, 1), preview.lines[0].old_line);
    try std.testing.expectEqual(@as(?u32, 1), preview.lines[0].new_line);
    try std.testing.expectEqualStrings("alpha", preview.lines[0].text);
    try std.testing.expectEqual(PreviewOp.deletion, preview.lines[1].op);
    try std.testing.expectEqualStrings("before", preview.lines[1].text);
    try std.testing.expectEqual(PreviewOp.addition, preview.lines[2].op);
    try std.testing.expectEqualStrings("after", preview.lines[2].text);
    try std.testing.expectEqual(PreviewOp.context, preview.lines[3].op);
    try std.testing.expectEqual(@as(?u32, 3), preview.lines[3].old_line);
    try std.testing.expectEqual(@as(?u32, 3), preview.lines[3].new_line);
    try std.testing.expectEqualStrings("omega", preview.lines[3].text);
    try std.testing.expect(!preview.truncated);
}

test "buildBoundedPreview adds context only for one hunk with spare row slots" {
    const Row = struct { PreviewOp, []const u8 };
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
        max_lines: usize = max_preview_lines,
        rows: []const Row,
    }{
        // One exact context line only on the side of the hunk that has one.
        .{ .old_text = "before\nomega\n", .new_text = "after\nomega\n", .rows = &.{
            .{ .deletion, "before" },
            .{ .addition, "after" },
            .{ .context, "omega" },
        } },
        .{ .old_text = "alpha\nbefore\n", .new_text = "alpha\nafter\n", .rows = &.{
            .{ .context, "alpha" },
            .{ .deletion, "before" },
            .{ .addition, "after" },
        } },
        // A lone spare slot is not spent on one of two interior contexts.
        .{ .old_text = "alpha\nbefore\nomega\n", .new_text = "alpha\nafter\nomega\n", .max_lines = 3, .rows = &.{
            .{ .deletion, "before" },
            .{ .addition, "after" },
        } },
        // Several hunks never get synthesized context.
        .{ .old_text = "alpha\nbefore\nmiddle\nold\nomega\n", .new_text = "alpha\nafter\nmiddle\nnew\nomega\n", .rows = &.{
            .{ .deletion, "before" },
            .{ .addition, "after" },
            .{ .deletion, "old" },
            .{ .addition, "new" },
        } },
    };
    for (cases) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{ .max_lines = case.max_lines },
        );
        defer preview.deinit(std.testing.allocator);

        try std.testing.expectEqual(case.rows.len, preview.lines.len);
        for (case.rows, preview.lines) |want, got| {
            try std.testing.expectEqual(want[0], got.op);
            try std.testing.expectEqualStrings(want[1], got.text);
        }
    }
}

test "buildBoundedPreview elision reports the omitted additions and deletions" {
    var mixed = try buildBoundedPreview(
        std.testing.allocator,
        "a\nb\nc\nd\ne\n",
        "v\nw\nx\ny\nz\n",
        .{},
    );
    defer mixed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), mixed.additions);
    try std.testing.expectEqual(@as(usize, 5), mixed.deletions);
    try std.testing.expectEqual(@as(usize, 6), mixed.lines.len);
    try std.testing.expect(mixed.truncated);
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    var elisions: usize = 0;
    var elision_text: []const u8 = "";
    for (mixed.lines) |line| {
        retained_additions += @intFromBool(line.op == .addition);
        retained_deletions += @intFromBool(line.op == .deletion);
        if (line.op == .elision) {
            elisions += 1;
            elision_text = line.text;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), elisions);
    const expected = try std.fmt.allocPrint(
        std.testing.allocator,
        "⋯ +{d} -{d} omitted",
        .{ mixed.additions - retained_additions, mixed.deletions - retained_deletions },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, elision_text);

    // One-sided changes name only the omitted polarity.
    const one_sided = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
        expected: []const u8,
    }{
        .{ .old_text = "", .new_text = "1\n2\n3\n4\n5\n6\n7\n", .expected = "⋯ +2 omitted" },
        .{ .old_text = "1\n2\n3\n4\n5\n6\n7\n", .new_text = "", .expected = "⋯ -2 omitted" },
    };
    for (one_sided) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{},
        );
        defer preview.deinit(std.testing.allocator);

        var found = false;
        for (preview.lines) |line| {
            if (line.op != .elision) continue;
            found = true;
            try std.testing.expectEqualStrings(case.expected, line.text);
        }
        try std.testing.expect(found);
    }
}

test "file review exposes every changed line beyond the bounded preview cap" {
    const alloc = std.testing.allocator;
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..31) |line_number| {
        var line: [32]u8 = undefined;
        try after.appendSlice(
            alloc,
            try std.fmt.bufPrint(&line, "line {d}\n", .{line_number}),
        );
    }

    var review = try FileReview.init(alloc, "", after.items);
    defer review.deinit(alloc);

    var viewport = try review.viewport(alloc, 24, 6);
    defer viewport.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 30), review.rowCount());
    try std.testing.expectEqual(@as(usize, 6), viewport.lines.len);
    try std.testing.expectEqual(@as(?u32, 25), viewport.lines[0].new_line);
    try std.testing.expectEqualStrings("line 25", viewport.lines[0].text);
    try std.testing.expectEqual(@as(?u32, 30), viewport.lines[5].new_line);
    try std.testing.expectEqualStrings("line 30", viewport.lines[5].text);
}

test "fallback file review seeks to replacement boundaries" {
    const alloc = std.testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..2049) |line_number| {
        var line: [32]u8 = undefined;
        try before.appendSlice(
            alloc,
            try std.fmt.bufPrint(&line, "old-{d:0>4}\n", .{line_number}),
        );
        try after.appendSlice(
            alloc,
            try std.fmt.bufPrint(&line, "new-{d:0>4}\n", .{line_number}),
        );
    }

    var review = try FileReview.init(alloc, before.items, after.items);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4096), review.rowCount());

    var middle = try review.viewport(alloc, 2047, 2);
    defer middle.deinit(alloc);
    try std.testing.expectEqual(PreviewOp.deletion, middle.lines[0].op);
    try std.testing.expectEqualStrings("old-2048", middle.lines[0].text);
    try std.testing.expectEqual(PreviewOp.addition, middle.lines[1].op);
    try std.testing.expectEqualStrings("new-0001", middle.lines[1].text);

    var tail = try review.viewport(alloc, review.rowCount() - 2, 2);
    defer tail.deinit(alloc);
    try std.testing.expectEqualStrings("new-2047", tail.lines[0].text);
    try std.testing.expectEqualStrings("new-2048", tail.lines[1].text);
}

test "file review projects five context lines and exact computed elisions" {
    const alloc = std.testing.allocator;
    const before =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "old-one\n" ++
        "middle-01\nmiddle-02\nmiddle-03\nmiddle-04\nmiddle-05\nmiddle-06\n" ++
        "middle-07\nmiddle-08\nmiddle-09\nmiddle-10\nmiddle-11\nmiddle-12\n" ++
        "old-two\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";
    const after =
        "lead-01\nlead-02\nlead-03\nlead-04\nlead-05\nlead-06\nlead-07\nlead-08\n" ++
        "new-one\n" ++
        "middle-01\nmiddle-02\nmiddle-03\nmiddle-04\nmiddle-05\nmiddle-06\n" ++
        "middle-07\nmiddle-08\nmiddle-09\nmiddle-10\nmiddle-11\nmiddle-12\n" ++
        "new-two\n" ++
        "tail-01\ntail-02\ntail-03\ntail-04\ntail-05\ntail-06\ntail-07\ntail-08\n";

    var review = try FileReview.init(alloc, before, after);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 27), review.rowCount());

    var rows = try review.viewport(alloc, 0, review.rowCount());
    defer rows.deinit(alloc);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[0].op);
    try std.testing.expectEqual(@as(usize, 3), rows.lines[0].elision_count);
    try std.testing.expectEqualStrings("", rows.lines[0].text);

    for (0..5) |index| {
        const line = rows.lines[index + 1];
        try std.testing.expectEqual(PreviewOp.context, line.op);
        try std.testing.expectEqual(@as(?u32, @intCast(index + 4)), line.old_line);
        try std.testing.expectEqual(@as(?u32, @intCast(index + 4)), line.new_line);
    }
    try std.testing.expectEqualStrings("lead-04", rows.lines[1].text);
    try std.testing.expectEqualStrings("lead-08", rows.lines[5].text);
    try std.testing.expectEqual(PreviewOp.deletion, rows.lines[6].op);
    try std.testing.expectEqualStrings("old-one", rows.lines[6].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[7].op);
    try std.testing.expectEqualStrings("new-one", rows.lines[7].text);

    try std.testing.expectEqualStrings("middle-01", rows.lines[8].text);
    try std.testing.expectEqualStrings("middle-05", rows.lines[12].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[13].op);
    try std.testing.expectEqual(@as(usize, 2), rows.lines[13].elision_count);
    try std.testing.expectEqualStrings("middle-08", rows.lines[14].text);
    try std.testing.expectEqualStrings("middle-12", rows.lines[18].text);
    try std.testing.expectEqualStrings("tail-01", rows.lines[21].text);
    try std.testing.expectEqualStrings("tail-05", rows.lines[25].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[26].op);
    try std.testing.expectEqual(@as(usize, 3), rows.lines[26].elision_count);
}

test "file review projects only proven fallback context with exact elisions" {
    const alloc = std.testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);

    for (1..1001) |line_number| {
        var line: [16]u8 = undefined;
        const formatted = try std.fmt.bufPrint(&line, "line-{d:0>4}\n", .{line_number});
        try before.appendSlice(alloc, formatted);
        try after.appendSlice(alloc, formatted);
        if (line_number == 500) {
            try after.appendSlice(alloc, "inserted-context-a\ninserted-context-b\n");
        }
    }

    var review = try FileReview.init(alloc, before.items, after.items);
    defer review.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 14), review.rowCount());

    var rows = try review.viewport(alloc, 0, review.rowCount());
    defer rows.deinit(alloc);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[0].op);
    try std.testing.expectEqual(@as(usize, 495), rows.lines[0].elision_count);
    try std.testing.expectEqualStrings("line-0496", rows.lines[1].text);
    try std.testing.expectEqualStrings("line-0500", rows.lines[5].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[6].op);
    try std.testing.expectEqual(@as(?u32, 501), rows.lines[6].new_line);
    try std.testing.expectEqualStrings("inserted-context-a", rows.lines[6].text);
    try std.testing.expectEqual(PreviewOp.addition, rows.lines[7].op);
    try std.testing.expectEqual(@as(?u32, 502), rows.lines[7].new_line);
    try std.testing.expectEqualStrings("inserted-context-b", rows.lines[7].text);
    try std.testing.expectEqualStrings("line-0501", rows.lines[8].text);
    try std.testing.expectEqual(@as(?u32, 501), rows.lines[8].old_line);
    try std.testing.expectEqual(@as(?u32, 503), rows.lines[8].new_line);
    try std.testing.expectEqualStrings("line-0505", rows.lines[12].text);
    try std.testing.expectEqual(PreviewOp.elision, rows.lines[13].op);
    try std.testing.expectEqual(@as(usize, 495), rows.lines[13].elision_count);
}

test "file review preserves replacements and trailing-newline markers" {
    const alloc = std.testing.allocator;

    var replacement = try FileReview.init(alloc, "old\n", "new\n");
    defer replacement.deinit(alloc);
    var replacement_rows = try replacement.viewport(alloc, 0, replacement.rowCount());
    defer replacement_rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), replacement_rows.lines.len);
    try std.testing.expectEqual(PreviewOp.deletion, replacement_rows.lines[0].op);
    try std.testing.expectEqualStrings("old", replacement_rows.lines[0].text);
    try std.testing.expectEqual(PreviewOp.addition, replacement_rows.lines[1].op);
    try std.testing.expectEqualStrings("new", replacement_rows.lines[1].text);

    var newline_change = try FileReview.init(alloc, "a\n", "a");
    defer newline_change.deinit(alloc);
    var newline_rows = try newline_change.viewport(alloc, 0, newline_change.rowCount());
    defer newline_rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), newline_rows.lines.len);
    try std.testing.expectEqual(PreviewOp.context, newline_rows.lines[0].op);
    try std.testing.expectEqualStrings("a", newline_rows.lines[0].text);
    try std.testing.expectEqual(PreviewOp.deletion, newline_rows.lines[1].op);
    try std.testing.expectEqualStrings(
        trailing_newline_removed_marker,
        newline_rows.lines[1].text,
    );
}

test "buildBoundedPreview rejects LCS matrix amplification from one-byte lines" {
    const alloc = std.testing.allocator;
    const line_count = 1001;
    var old_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer old_text.deinit(alloc);
    var new_text = try std.ArrayList(u8).initCapacity(alloc, line_count * 2);
    defer new_text.deinit(alloc);

    for (0..line_count) |_| {
        try old_text.appendSlice(alloc, "a\n");
        try new_text.appendSlice(alloc, "b\n");
    }

    var preview = try buildBoundedPreview(alloc, old_text.items, new_text.items, .{});
    defer preview.deinit(alloc);

    try std.testing.expectEqual(@as(usize, line_count), preview.additions);
    try std.testing.expectEqual(@as(usize, line_count), preview.deletions);
}

test "buildBoundedPreview fallback keeps exact counts and never invents context" {
    const cases = [_]struct {
        old_text: []const u8,
        new_text: []const u8,
        deletions: usize,
        additions: usize,
        elisions: usize,
        texts: []const []const u8 = &.{},
    }{
        // Common prefix and suffix are counted out, not shown.
        .{
            .old_text = "same\nold-a\nold-b\nlast\n",
            .new_text = "same\nnew-a\nlast\n",
            .deletions = 2,
            .additions = 1,
            .elisions = 0,
            .texts = &.{ "old-a", "old-b", "new-a" },
        },
        // An aligned middle line is a changed row on both sides, never context.
        .{
            .old_text = "start\nold-a\nmiddle\nold-b\nend\n",
            .new_text = "start\nnew-a\nmiddle\nnew-b\nend\n",
            .deletions = 3,
            .additions = 3,
            .elisions = 0,
        },
        // Beyond the row cap the elision still names what is omitted.
        .{
            .old_text = "same\n1\n2\n3\n4\n5\n6\nlast\n",
            .new_text = "same\na\nb\nc\nd\ne\nf\nlast\n",
            .deletions = 6,
            .additions = 6,
            .elisions = 1,
        },
    };
    for (cases) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            case.old_text,
            case.new_text,
            .{ .max_matrix_cells = 1 },
        );
        defer preview.deinit(std.testing.allocator);

        try std.testing.expectEqual(case.additions, preview.additions);
        try std.testing.expectEqual(case.deletions, preview.deletions);
        if (case.texts.len > 0) {
            try std.testing.expectEqual(case.texts.len, preview.lines.len);
            for (case.texts, preview.lines) |text, line| try std.testing.expectEqualStrings(text, line.text);
        }
        var elisions: usize = 0;
        for (preview.lines) |line| {
            try std.testing.expect(line.op != .context);
            if (line.op != .elision) continue;
            elisions += 1;
            try std.testing.expect(std.mem.find(u8, line.text, "omitted") != null);
            try std.testing.expect(std.mem.find(u8, line.text, "+") != null);
            try std.testing.expect(std.mem.find(u8, line.text, "-") != null);
        }
        try std.testing.expectEqual(case.elisions, elisions);
    }
}

test "buildBoundedPreview bounds rows and escapes terminal controls" {
    var preview = try buildBoundedPreview(
        std.testing.allocator,
        "",
        "\x1b[31mred\nsecond\nthird\nfourth\nfifth\nsixth\nseventh\n",
        .{},
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(preview.truncated);
    var encoded_bytes: usize = 0;
    for (preview.lines) |line| {
        try std.testing.expect(line.text.len <= 4096);
        try std.testing.expect(std.mem.indexOfScalar(u8, line.text, 0x1b) == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, line.text, '\n') == null);
        encoded_bytes += line.text.len;
    }
    try std.testing.expect(encoded_bytes <= max_encoded_preview_bytes);
    try std.testing.expect(std.mem.indexOf(u8, preview.lines[0].text, "\\x1b") != null);
}

test "buildBoundedPreview encoded budgets truncate rows without inventing an elision" {
    const cases = [_]struct {
        new_text: []const u8,
        line_cap: usize,
        total_cap: usize,
        rows: ?usize,
    }{
        .{ .new_text = "\x1b\x1b\x1b\x1b\n\x1b\x1b\x1b\x1b\n", .line_cap = 8, .total_cap = 12, .rows = null },
        .{ .new_text = "abcdefghijklmnopqrstuvwxyz\n", .line_cap = 8, .total_cap = 8, .rows = 1 },
    };
    for (cases) |case| {
        var preview = try buildBoundedPreview(
            std.testing.allocator,
            "",
            case.new_text,
            .{
                .max_encoded_line_bytes = case.line_cap,
                .max_encoded_preview_bytes = case.total_cap,
            },
        );
        defer preview.deinit(std.testing.allocator);

        try std.testing.expect(preview.truncated);
        var encoded_bytes: usize = 0;
        for (preview.lines) |line| {
            try std.testing.expect(line.op != .elision);
            try std.testing.expect(line.text.len <= case.line_cap);
            encoded_bytes += line.text.len;
        }
        try std.testing.expect(encoded_bytes <= case.total_cap);
        if (case.rows) |rows| {
            try std.testing.expectEqual(rows, preview.lines.len);
            try std.testing.expectEqual(PreviewOp.addition, preview.lines[0].op);
        }
    }
}

test "file change preview validates bounds and line number semantics" {
    const valid: FileChangePreview = .{
        .path = "note.txt",
        .lines = &.{
            .{ .op = .context, .old_line = 1, .new_line = 1, .text = "alpha" },
            .{ .op = .deletion, .old_line = 2, .text = "beta" },
            .{ .op = .addition, .new_line = 2, .text = "BETA" },
        },
        .additions = 1,
        .deletions = 1,
        .truncated = false,
    };
    try valid.validate();

    const invalid_lines = [_]PreviewLine{
        .{ .op = .context, .old_line = 1, .text = "missing new" },
        .{ .op = .addition, .old_line = 1, .new_line = 1, .text = "old forbidden" },
        .{ .op = .deletion, .old_line = 1, .new_line = 1, .text = "new forbidden" },
        .{ .op = .elision, .old_line = 1, .text = "..." },
        .{ .op = .notice, .new_line = 1, .text = "notice" },
        .{ .op = .addition, .new_line = 0, .text = "zero" },
    };
    for (invalid_lines) |line| {
        var invalid = valid;
        invalid.lines = &.{line};
        try std.testing.expectError(error.InvalidLineNumbers, invalid.validate());
    }

    var too_many_rows: [max_preview_lines + 1]PreviewLine = undefined;
    for (&too_many_rows) |*line| {
        line.* = .{ .op = .addition, .new_line = 1, .text = "x" };
    }
    var invalid = valid;
    invalid.lines = &too_many_rows;
    try std.testing.expectError(error.TooManyLines, invalid.validate());

    var long_path: [max_encoded_path_bytes + 1]u8 = undefined;
    invalid = valid;
    invalid.path = &long_path;
    try std.testing.expectError(error.PathTooLong, invalid.validate());

    var long_line: [max_encoded_line_bytes + 1]u8 = undefined;
    invalid = valid;
    invalid.lines = &.{.{ .op = .addition, .new_line = 1, .text = &long_line }};
    try std.testing.expectError(error.LineTooLong, invalid.validate());

    var aggregate_lines: [max_preview_lines]PreviewLine = undefined;
    var aggregate_text: [max_encoded_line_bytes]u8 = undefined;
    for (&aggregate_lines) |*line| {
        line.* = .{ .op = .addition, .new_line = 1, .text = &aggregate_text };
    }
    invalid = valid;
    invalid.lines = &aggregate_lines;
    invalid.additions = aggregate_lines.len;
    invalid.deletions = 0;
    try invalid.validate();
}
