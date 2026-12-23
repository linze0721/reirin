const std = @import("std");
const image_attachments = @import("../../core/images/image_attachments.zig");
const display_width = @import("../../core/shared/display_width.zig");
const ui_render = @import("../render.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;

pub const max_top_row_len: usize = 512;

pub fn appendClipped(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, width: u16) !void {
    const width_usize: usize = width;
    if (width_usize == 0) return;

    var visible: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, i);
            try out.appendSlice(alloc, bytes[i..end]);
            i = end;
            continue;
        }
        if (bytes[i] == '\n' or bytes[i] == '\r') {
            if (visible + 1 > width_usize) break;
            try out.append(alloc, ' ');
            visible += 1;
            i += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(bytes, i);
        const cell_width = unit.cell_width;
        if (visible + cell_width > width_usize) break;

        try out.appendSlice(alloc, bytes[i .. i + unit.byte_len]);
        visible += cell_width;
        i += unit.byte_len;
    }
}

pub fn cloneClipped(alloc: Allocator, bytes: []const u8, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try appendClipped(alloc, &row, bytes, width);
    return row;
}

pub fn cloneClippedWithReset(alloc: Allocator, bytes: []const u8, width: u16) !std.ArrayList(u8) {
    var row = try cloneClipped(alloc, bytes, width);
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

const EllipsisPlacement = enum {
    trailing,
    middle,
    prefix_biased,
};

pub fn appendSingleLineEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .trailing);
}

pub fn appendSingleLineMiddleEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .middle);
}

pub fn appendSingleLinePrefixBiasedEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .prefix_biased);
}

fn appendProjectedSingleLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
    placement: EllipsisPlacement,
) !void {
    if (width == 0) return;

    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(alloc);
    for (text) |byte| {
        try normalized.append(alloc, if (byte == '\n' or byte == '\r') ' ' else byte);
    }

    if (display_width.visibleWidth(normalized.items) <= width) {
        try out.appendSlice(alloc, normalized.items);
        return;
    }
    if (width == 1) {
        try out.appendSlice(alloc, "…");
        return;
    }

    const content_width = width - 1;
    switch (placement) {
        .trailing => {
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, content_width));
            try out.appendSlice(alloc, "…");
        },
        .middle => {
            const prefix_width = (content_width + 1) / 2;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
        .prefix_biased => {
            const prefix_width = content_width - content_width / 4;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
    }
}

pub fn appendAbsoluteColumn(alloc: Allocator, out: *std.ArrayList(u8), col: u16) !void {
    var buf: [16]u8 = undefined;
    const seq = try std.fmt.bufPrint(&buf, "\x1b[{d}G", .{col});
    try out.appendSlice(alloc, seq);
}

/// Pads `out` with spaces until its visible width reaches `target_col`.
/// No-op when the row is already at or past the column.
pub fn appendSpacesToColumn(alloc: Allocator, out: *std.ArrayList(u8), target_col: usize) !void {
    const current = display_width.visibleWidthIgnoringAnsi(out.items);
    if (current >= target_col) return;
    try out.appendNTimes(alloc, ' ', target_col - current);
}

test "clipped image badge closes OSC 8 before following cells" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try image_attachments.writeImageBadgeClipped(&out.writer, 1, "/tmp/a.png", 1, .en);
    try out.writer.writeAll("Z");

    var grid = try vt_emulator.Grid.init(alloc, 8, 1);
    defer grid.deinit();
    try grid.feed(out.written());

    const badge_cell = grid.cellAt(1, 1).?;
    const following_cell = grid.cellAt(1, 2).?;
    try std.testing.expectEqual(@as(u21, '['), badge_cell.codepoint);
    try std.testing.expect(badge_cell.style.hyperlink_id != 0);
    try std.testing.expectEqual(@as(u32, 0), following_cell.style.hyperlink_id);
}

test "footer clipping keeps whole Unicode display units within tiny widths" {
    const alloc = std.testing.allocator;
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";
    const text_presentation = "\u{2600}\u{FE0E}";
    const cases = [_]struct { input: []const u8, width: u16, expected: []const u8 }{
        .{ .input = "界\xcc\x81\n[Image #5]", .width = 0, .expected = "" },
        // A combining mark stays with its base; the content after LF is suppressed.
        .{ .input = "界\xcc\x81\n[Image #5]", .width = 2, .expected = "界\xcc\x81" },
        .{ .input = emoji, .width = 1, .expected = "" },
        .{ .input = emoji, .width = 2, .expected = emoji },
        .{ .input = text_presentation, .width = 1, .expected = text_presentation },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        try appendClipped(alloc, &out, case.input, case.width);
        try std.testing.expectEqualStrings(case.expected, out.items);
    }
}

test "single line ellipsis projections preserve semantic tails" {
    const alloc = std.testing.allocator;

    var trailing: std.ArrayList(u8) = .empty;
    defer trailing.deinit(alloc);
    try appendSingleLineEllipsized(alloc, &trailing, "abcdef", 4);
    try std.testing.expectEqualStrings("abc…", trailing.items);

    var middle: std.ArrayList(u8) = .empty;
    defer middle.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &middle, "abcdef", 5);
    try std.testing.expectEqualStrings("ab…ef", middle.items);

    var prefix_biased: std.ArrayList(u8) = .empty;
    defer prefix_biased.deinit(alloc);
    try appendSingleLinePrefixBiasedEllipsized(alloc, &prefix_biased, "abcdefghijkl", 7);
    try std.testing.expectEqualStrings("abcde…l", prefix_biased.items);

    var exact: std.ArrayList(u8) = .empty;
    defer exact.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &exact, "a\nb", 3);
    try std.testing.expectEqualStrings("a b", exact.items);

    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &one, "界a", 1);
    try std.testing.expectEqualStrings("…", one.items);

    var unicode: std.ArrayList(u8) = .empty;
    defer unicode.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &unicode, "界abcdef", 5);
    try std.testing.expectEqualStrings("界…ef", unicode.items);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(unicode.items));

    var zero: std.ArrayList(u8) = .empty;
    defer zero.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &zero, "abcdef", 0);
    try std.testing.expectEqual(@as(usize, 0), zero.items.len);
}

test "i18n row padding and ellipsis measure CJK terminal cells" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "中文设置", "日本語設定" }) |label| {
        for ([_]u16{ 0, 1, 2, 3, 5, 9 }) |width| {
            var row: std.ArrayList(u8) = .empty;
            defer row.deinit(alloc);
            try row.appendSlice(alloc, ui_render.dim_style);
            try appendSingleLineEllipsized(alloc, &row, label, width);
            try appendSpacesToColumn(alloc, &row, width);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
            try std.testing.expectEqual(@as(usize, width), display_width.visibleWidthIgnoringAnsi(row.items));
        }
    }
}
