const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const i18n = @import("../i18n/i18n.zig");
const Allocator = std.mem.Allocator;

/// Pasted text stays visible inline until it exceeds the threshold; oversized
/// blocks collapse to placeholders and expand again before submit.
pub const large_paste_char_threshold: usize = 1000;

/// A block of pasted text replaced in the input by a short
/// `[Pasted text #N, M lines]` placeholder. The containing list owns
/// `text` and releases it through `clearBlocks` or `deinitBlocks`.
pub const PastedBlock = struct {
    id: usize,
    text: []u8,
    line_count: usize,
    span: entity_spans.Span = .{ .raw_start = 0, .raw_end = 0 },
};

/// Releases every backing text allocation and the list allocation.
pub fn deinitBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| mem_utils.free(alloc, block.text);
    blocks.deinit(alloc);
}

/// Releases every backing text allocation while retaining the list capacity.
pub fn clearBlocks(alloc: Allocator, blocks: *std.ArrayList(PastedBlock)) void {
    for (blocks.items) |block| mem_utils.free(alloc, block.text);
    blocks.clearRetainingCapacity();
}

pub fn countLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    var lines: usize = 1;
    for (bytes) |b| {
        if (b == '\n') lines += 1;
    }
    // A trailing newline shouldn't inflate the count.
    if (bytes[bytes.len - 1] == '\n') lines -= 1;
    return lines;
}

fn countCodepoints(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const width = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        i += @min(width, bytes.len - i);
        count += 1;
    }
    return count;
}

pub fn shouldUsePlaceholder(bytes: []const u8) bool {
    return countCodepoints(bytes) > large_paste_char_threshold;
}

/// Write the default English placeholder that stands in for a pasted block inside the input.
/// Returns the slice of `buf` that was filled.
pub fn formatPlaceholder(buf: []u8, id: usize, line_count: usize) ![]const u8 {
    return formatPlaceholderForLocale(buf, .en, id, line_count);
}

/// Write the localized placeholder that stands in for a pasted block inside the input.
/// Returns the slice of `buf` that was filled.
pub fn formatPlaceholderForLocale(buf: []u8, locale: i18n.Locale, id: usize, line_count: usize) ![]const u8 {
    return if (line_count == 1)
        i18n.ui_footer.bufPrint(buf, locale, .pasted_text_one, .{ id, line_count })
    else
        i18n.ui_footer.bufPrint(buf, locale, .pasted_text_many, .{ id, line_count });
}

/// Replace every registered pasted-text span with its matching block content.
/// If nothing matches, returns `text` and `owned=false` — callers must not free
/// the result in that case.
const ExpandResult = struct {
    text: []const u8,
    owned: bool,
};

pub fn expand(alloc: Allocator, text: []const u8, blocks: []const PastedBlock) !ExpandResult {
    if (blocks.len == 0) {
        return .{ .text = text, .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    var expanded_any = false;
    while (i < text.len) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            try out.appendSlice(alloc, block.text);
            i = block.span.raw_end;
            expanded_any = true;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text, .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

/// Expands registered paste spans fully contained in `[range_start, range_end)`.
/// The returned text contains only that range.
pub fn expandRange(
    alloc: Allocator,
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) !ExpandResult {
    if (range_start > range_end or range_end > text.len) return error.InvalidPasteRange;
    if (blocks.len == 0) {
        return .{ .text = text[range_start..range_end], .owned = false };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var expanded_any = false;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                try out.appendSlice(alloc, block.text);
                i = block.span.raw_end;
                expanded_any = true;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }

    if (!expanded_any) {
        out.deinit(alloc);
        return .{ .text = text[range_start..range_end], .owned = false };
    }
    return .{ .text = try out.toOwnedSlice(alloc), .owned = true };
}

/// Returns the byte length after registered paste placeholders are expanded.
/// Null means the requested range is invalid or its length overflowed.
pub fn expandedRangeLen(
    text: []const u8,
    blocks: []const PastedBlock,
    range_start: usize,
    range_end: usize,
) ?usize {
    if (range_start > range_end or range_end > text.len) return null;
    if (blocks.len == 0) return range_end - range_start;

    var expanded_len: usize = 0;
    var i = range_start;
    while (i < range_end) {
        if (registeredBlockStartingAt(text, blocks, i)) |block| {
            if (block.span.raw_end <= range_end) {
                expanded_len = std.math.add(
                    usize,
                    expanded_len,
                    block.text.len,
                ) catch return null;
                i = block.span.raw_end;
                continue;
            }
        }
        expanded_len = std.math.add(usize, expanded_len, 1) catch return null;
        i += 1;
    }
    return expanded_len;
}

pub fn expandedLen(text: []const u8, blocks: []const PastedBlock) ?usize {
    var expanded_len = text.len;
    for (blocks) |block| {
        if (!isRegisteredBlock(text, block)) continue;
        const placeholder_len = block.span.raw_end - block.span.raw_start;
        if (block.text.len >= placeholder_len) {
            expanded_len = std.math.add(
                usize,
                expanded_len,
                block.text.len - placeholder_len,
            ) catch return null;
        } else {
            expanded_len = std.math.sub(
                usize,
                expanded_len,
                placeholder_len - block.text.len,
            ) catch return null;
        }
    }
    return expanded_len;
}

fn registeredBlockStartingAt(text: []const u8, blocks: []const PastedBlock, raw_start: usize) ?PastedBlock {
    for (blocks) |block| {
        if (block.span.raw_start < raw_start) continue;
        if (block.span.raw_start > raw_start) return null;
        if (!isRegisteredBlock(text, block)) return null;
        return block;
    }
    return null;
}

fn isRegisteredBlock(text: []const u8, block: PastedBlock) bool {
    if (!block.span.isValid(text.len)) return false;
    const slice = text[block.span.raw_start..block.span.raw_end];
    var placeholder_buf: [96]u8 = undefined;
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        if (formatPlaceholderForLocale(
            &placeholder_buf,
            locale,
            block.id,
            block.line_count,
        )) |canonical| {
            if (std.mem.eql(u8, slice, canonical)) return true;
        } else |_| {}
    }
    return false;
}

pub fn registeredPlaceholderSpanStartingAt(
    text: []const u8,
    raw_start: usize,
    blocks: []const PastedBlock,
) ?PlaceholderSpan {
    const block = registeredBlockStartingAt(text, blocks, raw_start) orelse return null;
    return .{
        .start = block.span.raw_start,
        .end = block.span.raw_end,
        .id = block.id,
    };
}

const PlaceholderSpan = struct { start: usize, end: usize, id: usize };

/// Maps a byte offset in placeholder-bearing input into the expanded text.
/// Returns null when the offset lands inside a placeholder span.
pub fn projectOffsetThroughExpansion(
    raw_input: []const u8,
    pasted_blocks: []const PastedBlock,
    raw_offset: usize,
) ?usize {
    if (raw_offset > raw_input.len) return null;
    var input_offset: usize = 0;
    var output_offset: usize = 0;
    while (input_offset < raw_offset) {
        if (registeredBlockStartingAt(raw_input, pasted_blocks, input_offset)) |block| {
            if (raw_offset < block.span.raw_end) return null;
            output_offset = std.math.add(
                usize,
                output_offset,
                block.text.len,
            ) catch return null;
            input_offset = block.span.raw_end;
            continue;
        }
        input_offset += 1;
        output_offset = std.math.add(usize, output_offset, 1) catch return null;
    }
    return output_offset;
}

test "shouldUsePlaceholder matches large paste threshold" {
    try std.testing.expect(!shouldUsePlaceholder("hello"));
    try std.testing.expect(!shouldUsePlaceholder("x" ** large_paste_char_threshold));
    try std.testing.expect(shouldUsePlaceholder("x" ** (large_paste_char_threshold + 1)));
    try std.testing.expect(!shouldUsePlaceholder("\xc3\xa9" ** large_paste_char_threshold));
    try std.testing.expect(shouldUsePlaceholder("\xc3\xa9" ** (large_paste_char_threshold + 1)));
}

test "expand replaces only canonical registered placeholder spans" {
    const alloc = std.testing.allocator;
    const two_lines = "[Pasted text #1, 2 lines]";
    const one_line = "[Pasted text #1, 1 line]";
    const unknown = "before [Pasted text #9, 4 lines] ";
    const Case = struct {
        input: []const u8,
        blocks: []const PastedBlock,
        expected: []const u8,
        owned: bool,
    };
    const cases = [_]Case{
        .{
            .input = "prefix " ++ two_lines ++ " suffix",
            .blocks = &.{.{
                .id = 1,
                .text = @constCast("hello\nworld"),
                .line_count = 2,
                .span = .{ .raw_start = "prefix ".len, .raw_end = "prefix ".len + two_lines.len },
            }},
            .expected = "prefix hello\nworld suffix",
            .owned = true,
        },
        .{
            .input = unknown ++ one_line,
            .blocks = &.{.{
                .id = 1,
                .text = @constCast("X"),
                .line_count = 1,
                .span = .{ .raw_start = unknown.len, .raw_end = unknown.len + one_line.len },
            }},
            .expected = unknown ++ "X",
            .owned = true,
        },
        .{
            .input = one_line ++ " typed [Pasted text #1, 999 lines]",
            .blocks = &.{.{
                .id = 1,
                .text = @constCast("original"),
                .line_count = 1,
                .span = .{ .raw_start = 0, .raw_end = one_line.len },
            }},
            .expected = "original typed [Pasted text #1, 999 lines]",
            .owned = true,
        },
        .{
            .input = "typed over the placeholder bytes",
            .blocks = &.{.{
                .id = 1,
                .text = @constCast("stale"),
                .line_count = 1,
                .span = .{ .raw_start = 0, .raw_end = one_line.len },
            }},
            .expected = "typed over the placeholder bytes",
            .owned = false,
        },
        .{
            .input = "nothing to replace",
            .blocks = &.{},
            .expected = "nothing to replace",
            .owned = false,
        },
    };

    for (cases) |case| {
        const result = try expand(alloc, case.input, case.blocks);
        defer if (result.owned) alloc.free(result.text);
        try std.testing.expectEqualStrings(case.expected, result.text);
        try std.testing.expectEqual(case.owned, result.owned);
        if (!case.owned) try std.testing.expectEqual(case.input.ptr, result.text.ptr);
    }
}

test "offset projection and expanded lengths treat registered paste backing as one unit" {
    const alloc = std.testing.allocator;
    const placeholder = "[Pasted text #1, 1 line]";
    const input = "ab" ++ placeholder ++ "cd";
    var blocks: std.ArrayList(PastedBlock) = .empty;
    defer deinitBlocks(alloc, &blocks);
    try blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "expanded"),
        .line_count = 1,
        .span = .{
            .raw_start = "ab".len,
            .raw_end = "ab".len + placeholder.len,
        },
    });

    try std.testing.expectEqual(@as(?usize, 2), projectOffsetThroughExpansion(input, blocks.items, 2));
    try std.testing.expectEqual(@as(?usize, null), projectOffsetThroughExpansion(input, blocks.items, 3));
    try std.testing.expectEqual(
        @as(?usize, "abexpanded".len),
        projectOffsetThroughExpansion(input, blocks.items, "ab".len + placeholder.len),
    );
    try std.testing.expectEqual(
        @as(?usize, "abexpandedcd".len),
        projectOffsetThroughExpansion(input, blocks.items, input.len),
    );
    try std.testing.expectEqual(@as(?usize, null), projectOffsetThroughExpansion(input, blocks.items, input.len + 1));

    try std.testing.expectEqual(@as(?usize, "abexpandedcd".len), expandedLen(input, blocks.items));
    try std.testing.expectEqual(
        @as(?usize, "expanded".len),
        expandedRangeLen(input, blocks.items, "ab".len, "ab".len + placeholder.len),
    );
}

test "formatPlaceholderForLocale localizes placeholders and expand recognizes them" {
    const alloc = std.testing.allocator;
    var en_buf: [96]u8 = undefined;
    var zh_buf: [96]u8 = undefined;
    var ja_buf: [96]u8 = undefined;
    const en_one = try formatPlaceholderForLocale(&en_buf, .en, 1, 1);
    try std.testing.expectEqualStrings("[Pasted text #1, 1 line]", en_one);
    const en_many = try formatPlaceholderForLocale(&en_buf, .en, 2, 3);
    try std.testing.expectEqualStrings("[Pasted text #2, 3 lines]", en_many);

    const zh_two = try formatPlaceholderForLocale(&zh_buf, .zh, 1, 2);
    try std.testing.expectEqualStrings("[已粘贴文本 #1，2 行]", zh_two);
    const ja_two = try formatPlaceholderForLocale(&ja_buf, .ja, 1, 2);
    try std.testing.expectEqualStrings("[貼り付けテキスト #1、2 行]", ja_two);

    const zh_input = try std.fmt.allocPrint(alloc, "前 {s} 后", .{zh_two});
    defer alloc.free(zh_input);
    const blocks = [_]PastedBlock{.{
        .id = 1,
        .text = @constCast("line1\nline2"),
        .line_count = 2,
        .span = .{ .raw_start = "前 ".len, .raw_end = "前 ".len + zh_two.len },
    }};
    const expanded = try expand(alloc, zh_input, &blocks);
    defer if (expanded.owned) alloc.free(expanded.text);
    try std.testing.expect(expanded.owned);
    try std.testing.expectEqualStrings("前 line1\nline2 后", expanded.text);
    try std.testing.expect(registeredPlaceholderSpanStartingAt(zh_input, "前 ".len, &blocks) != null);
}
