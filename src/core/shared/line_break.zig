const std = @import("std");
const display_width = @import("display_width.zig");

pub const Fit = struct { end: usize, next: usize, cells: usize };

fn isOpening(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', '（', '「', '『', '【', '《', '〈', '〔', '［', '｛', '｢' => true,
        else => false,
    };
}

fn isClosing(cp: u21) bool {
    return switch (cp) {
        ',', '.', ';', ':', '!', '?', ')', ']', '}', '，', '。', '、', '；', '：', '！', '？', '）', '」', '』', '】', '》', '〉', '…', '〕', '］', '｝', '｣', '｡', '､' => true,
        else => false,
    };
}

fn isEastAsian(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x11ff) or
        (cp >= 0x2e80 and cp <= 0xa4cf) or
        (cp >= 0xa960 and cp <= 0xa97f) or
        (cp >= 0xac00 and cp <= 0xd7ff) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe6f) or
        (cp >= 0xff01 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x20000 and cp <= 0x3fffd);
}

fn skipAnsi(text: []const u8, start: usize) usize {
    var index = start;
    while (index < text.len and text[index] == 0x1b) {
        index = display_width.ansiSequenceEnd(text, index);
    }
    return index;
}

fn codepoint(text: []const u8, start: usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch return text[start];
    if (start + len > text.len) return text[start];
    return std.unicode.utf8Decode(text[start .. start + len]) catch text[start];
}

fn isBreakSpace(text: []const u8, index: usize) bool {
    if (!std.ascii.isWhitespace(text[index])) return false;
    const next = index + 1;
    return next >= text.len or text[next] < 128 or display_width.displayUnitAt(text, next).cell_width != 0;
}

/// Fits one logical row without allocation. ANSI controls have zero width and
/// display units (including combining marks and emoji sequences) stay intact.
/// A zero-length fit means the next display unit cannot fit; callers choose
/// their existing tiny-width presentation rather than splitting that unit.
pub fn fit(text: []const u8, max_cells: usize) Fit {
    var index: usize = 0;
    var cells: usize = 0;
    var previous: ?u21 = null;
    var last: ?Fit = null;
    while (index < text.len) {
        const visible = skipAnsi(text, index);
        if (visible == text.len) return .{ .end = visible, .next = visible, .cells = cells };
        const cp = codepoint(text, visible);
        if (cp == '\n' or cp == '\r') {
            const next = visible + @as(usize, if (cp == '\r' and visible + 1 < text.len and text[visible + 1] == '\n') 2 else 1);
            return .{ .end = visible, .next = next, .cells = cells };
        }
        const unit = display_width.displayUnitAt(text, visible);
        if (isBreakSpace(text, visible)) {
            var next = visible + 1;
            while (next < text.len and text[next] != '\n' and text[next] != '\r' and isBreakSpace(text, next)) : (next += 1) {}
            const after = skipAnsi(text, next);
            if (previous != null and (previous.? >= 128 or !std.ascii.isWhitespace(@intCast(previous.?))) and !isOpening(previous.?) and (after == text.len or !isClosing(codepoint(text, after)))) {
                last = .{ .end = visible, .next = next, .cells = cells };
            }
        } else if (previous) |prev| {
            if (unit.cell_width > 0 and (prev >= 128 or !std.ascii.isWhitespace(@intCast(prev))) and (isEastAsian(prev) or isEastAsian(cp)) and !isOpening(prev) and !isClosing(cp)) {
                last = .{ .end = index, .next = index, .cells = cells };
            }
        }
        if (unit.cell_width > max_cells - cells) {
            if (last) |boundary| return boundary;
            return .{ .end = index, .next = index, .cells = cells };
        }
        cells += unit.cell_width;
        index = visible + unit.byte_len;
        if (unit.cell_width > 0) previous = cp;
    }
    return .{ .end = index, .next = index, .cells = cells };
}

test "line break fits exact ASCII words and trims only break spaces" {
    const exact = fit("alpha beta", 10);
    try std.testing.expectEqualDeep(Fit{ .end = 10, .next = 10, .cells = 10 }, exact);
    const cut = fit("alpha   beta", 10);
    try std.testing.expectEqualStrings("alpha", "alpha   beta"[0..cut.end]);
    try std.testing.expectEqual(@as(usize, 8), cut.next);
    try std.testing.expectEqual(@as(usize, 5), cut.cells);
    try std.testing.expectEqual(@as(usize, 4), fit("alphabet", 4).end);
    try std.testing.expectEqual(@as(usize, 0), fit("界", 1).end);
    try std.testing.expectEqual(@as(usize, 0), fit("abc", 0).end);
}

test "line break fills CJK rows and keeps mixed ASCII words" {
    const text = "中文测试中文测试";
    const exact = fit(text, 8);
    try std.testing.expectEqualStrings("中文测试", text[0..exact.end]);
    try std.testing.expectEqual(@as(usize, 8), exact.cells);
    try std.testing.expectEqual(@as(usize, 8), fit(text, 9).cells);
    const mixed = "中文pytest输出测试";
    const cut = fit(mixed, 9);
    try std.testing.expectEqualStrings("中文", mixed[0..cut.end]);
    try std.testing.expectEqual(@as(usize, 10), fit(mixed, 10).cells);
    for ([_][]const u8{ "日本語カナかな", "한글문자테스트", "ＡＢＣ１２３" }) |sample| {
        try std.testing.expectEqual(@as(usize, 6), fit(sample, 7).cells);
    }
}

test "line break obeys kinsoku around opening and closing punctuation" {
    const closing = "中文测试，后续。结束";
    const cut = fit(closing, 8);
    try std.testing.expectEqualStrings("中文测", closing[0..cut.end]);
    const opening = "中文（测试）后续";
    const other = fit(opening, 6);
    try std.testing.expectEqualStrings("中文", opening[0..other.end]);
    for ([_]u21{ '，', '。', '、', '；', '：', '！', '？', '）', '」', '』', '】', '》', '〉', '…' }) |punctuation| {
        var buf: [32]u8 = undefined;
        var encoded: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(punctuation, &encoded);
        const sample = try std.fmt.bufPrint(&buf, "中文{s}后续", .{encoded[0..len]});
        const boundary = fit(sample, 4);
        try std.testing.expectEqualStrings("中", sample[0..boundary.end]);
    }
}

test "line break preserves graphemes ANSI links and hard newlines" {
    for ([_][]const u8{ "e\u{301}", "👩‍💻", "🇯🇵", "☀\u{fe0f}" }) |unit| {
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{s}{s}", .{ unit, unit });
        const cut = fit(text, display_width.visibleWidth(unit));
        try std.testing.expectEqualStrings(unit, text[0..cut.end]);
    }
    const marked_space = "ab \u{301}cd";
    const marked_cut = fit(marked_space, 3);
    try std.testing.expectEqualStrings("ab \u{301}", marked_space[0..marked_cut.end]);
    try std.testing.expectEqual(marked_cut.end, marked_cut.next);
    const styled = "\x1b]8;;https://example.com\x1b\\\x1b[1m中文测试\x1b[0m\x1b]8;;\x1b\\";
    const cut = fit(styled, 4);
    try std.testing.expectEqual(@as(usize, 4), cut.cells);
    try std.testing.expect(std.mem.endsWith(u8, styled[0..cut.end], "中文"));
    try std.testing.expectEqualDeep(Fit{ .end = 2, .next = 4, .cells = 2 }, fit("ab\r\ncd", 10));
    try std.testing.expectEqual(@as(usize, 0), fit("", 5).end);
}
