// Renders submitted user turns and owns their row collection and wrapping.
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const SgrState = @import("pacer.zig").SgrState;
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const visual_layout = @import("../input/visual_layout.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const i18n = @import("../../core/i18n/i18n.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

const shared_theme = @import("../../core/shared/theme.zig");

const reset_style = "\x1b[0m";
// Submitted prompts read as normal primary text; the quiet tertiary rail
// alone carries attribution.
const prompt_text_style = "";
const restore_prompt_text_style = reset_style ++ prompt_text_style;
const user_turn_rail = "│";
const osc8_prefix = "\x1b]8;;";
const osc8_terminator = "\x1b\\";
const osc8_close = osc8_prefix ++ osc8_terminator;

var accent_style: []const u8 = shared_theme.reirin_dark.user_card_accent_style;

var marker_style: []const u8 = shared_theme.reirin_dark.user_card_marker_style;

var correction_style: []const u8 = shared_theme.reirin_dark.dim_style;

pub fn setStyle(light: bool, terminal_bg: ?Rgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg);
}

pub fn applyTheme(theme: shared_theme.Theme, _: ?Rgb) void {
    marker_style = theme.user_card_marker_style;
    accent_style = theme.user_card_accent_style;
    correction_style = theme.dim_style;
}

pub fn promptMarkerStyle() []const u8 {
    return marker_style;
}

fn emitRow(writer: *std.Io.Writer, content: []const u8) !void {
    try writer.writeAll(content);
    try writer.writeAll(reset_style);
    try writer.writeByte('\n');
}

// Submitted turns wrap at the terminal edge after the rail slot, capped at the
// shared readable prose measure.
fn rowBudget(cols: u16) usize {
    const window: usize = if (cols > 2) @as(usize, cols) - 2 else 0;
    return @min(window, assistant_wrap.readable_measure_cells);
}

// Returns the row end and resume offset for `text`. When not even one display
// unit fits, emits that whole unit and its zero-width marks so the loop
// advances without splitting it.
fn rowCut(text: []const u8, row_budget: usize) line_break.Fit {
    const cut = line_break.fit(text, row_budget);
    if (cut.next > 0) return cut;
    var end: usize = 0;
    while (end < text.len and text[end] == 0x1b) {
        end = display_width.ansiSequenceEnd(text, end);
    }
    const unit = display_width.displayUnitAt(text, end);
    end += unit.byte_len;
    while (end < text.len and text[end] >= 0x80) {
        const mark = display_width.displayUnitAt(text, end);
        if (mark.cell_width != 0) break;
        end += mark.byte_len;
    }
    return .{ .end = end, .next = end, .cells = unit.cell_width };
}

fn buildUserPromptCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    locale: i18n.Locale,
) ![]u8 {
    return buildUserPromptCardWithSkillTokens(alloc, text, images, cols, &.{}, locale);
}

pub fn buildUserPromptCardWithSkillTokens(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    locale: i18n.Locale,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinks(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        false,
        locale,
    );
}

fn buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    locale: i18n.Locale,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        null,
        locale,
    );
}

pub fn buildUserPromptCardTailForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    max_rows: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    locale: i18n.Locale,
) ![]u8 {
    // The pending-frame path retains only the newest rows that fit its current
    // transcript band; canonical formatting remains shared with ordinary turns.
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        max_rows,
        locale,
    );
}

fn buildUserPromptCardWithSkillTokensAndLinks(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
    locale: i18n.Locale,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        linked_images,
        null,
        null,
        locale,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildUserPromptCardWithSkillTokensAndLinksInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
    locale: i18n.Locale,
) ![]u8 {
    const window = rowBudget(cols);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    if (window == 0) {
        try build_checkpoint.consume(checkpoint, text.len +| images.len);
        return out.toOwnedSlice();
    }
    if (text.len == 0 and images.len == 0) {
        return out.toOwnedSlice();
    }

    const token_text = if (skill_tokens.len > 0)
        try renderSkillTokensForCard(alloc, text, skill_tokens)
    else
        text;
    defer if (skill_tokens.len > 0) mem_utils.free(alloc, token_text);

    var expanded_buf: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&expanded_buf);
    const display_text = if (images.len > 0) blk: {
        try writeImageBadges(&expanded_buf.writer, token_text, images, linked_images, locale);
        break :blk expanded_buf.written();
    } else token_text;

    var rows: std.ArrayList([]const u8) = .empty;
    defer {
        for (rows.items) |r| mem_utils.free(alloc, r);
        rows.deinit(alloc);
    }

    var row_buf: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&row_buf);

    try collectLogicalLinesWithFirstPrefix(
        alloc,
        &rows,
        &row_buf,
        display_text,
        window,
        checkpoint,
        max_rows,
        prompt_text_style,
    );

    for (rows.items) |content| {
        try emitRow(&out.writer, content);
    }

    return out.toOwnedSlice();
}

const CorrectionDetail = enum {
    /// Inline transcript: the `✎ Corrected N spots` marker only.
    marker,
    /// Full transcript: the marker, the typed original, and every edit.
    full,
};

/// Dim rail rows describing a corrected user prompt, appended after the card
/// built from the corrected text. The marker appears only when edits were
/// applied; the full detail always shows the typed original. Empty when there
/// is no correction, or in the inline view when it applied no edits. Caller
/// owns the result.
pub fn buildCorrectionRowsInterruptible(
    alloc: std.mem.Allocator,
    correction: ?types.PromptCorrection,
    cols: u16,
    detail: CorrectionDetail,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    locale: i18n.Locale,
) ![]u8 {
    const value = correction orelse return &.{};
    if (detail == .marker and value.edits.len == 0) return &.{};
    const window = rowBudget(cols);
    if (window == 0) return &.{};

    var logical: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&logical);
    if (value.edits.len == 1) {
        try i18n.ui_transcript.format(&logical.writer, locale, .correction_marker_one, .{value.edits.len});
    } else if (value.edits.len > 1) {
        try i18n.ui_transcript.format(&logical.writer, locale, .correction_marker_many, .{value.edits.len});
    }
    if (detail == .full) {
        if (value.edits.len > 0) try logical.writer.writeByte('\n');
        try logical.writer.writeAll(i18n.ui_transcript.text(locale, .correction_original));
        try logical.writer.writeAll(value.original);
        for (value.edits) |edit| {
            try logical.writer.writeByte('\n');
            try logical.writer.writeAll(edit.from);
            try logical.writer.writeAll(" → ");
            try logical.writer.writeAll(edit.to);
        }
    }

    var rows: std.ArrayList([]const u8) = .empty;
    defer {
        for (rows.items) |r| mem_utils.free(alloc, r);
        rows.deinit(alloc);
    }
    var row_buf: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&row_buf);
    try collectLogicalLinesWithFirstPrefix(
        alloc,
        &rows,
        &row_buf,
        logical.written(),
        window,
        checkpoint,
        null,
        correction_style,
    );

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    for (rows.items) |content| try emitRow(&out.writer, content);
    return out.toOwnedSlice();
}

/// The user card for `user.text` followed by its correction rows. Caller owns
/// the result.
pub fn buildCorrectedUserPromptCardInterruptible(
    alloc: std.mem.Allocator,
    user: types.UserTurn,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    detail: CorrectionDetail,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    locale: i18n.Locale,
) ![]u8 {
    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
        alloc,
        user.text,
        user.images,
        cols,
        skill_tokens,
        checkpoint,
        locale,
    );
    const rows = buildCorrectionRowsInterruptible(alloc, user.correction, cols, detail, checkpoint, locale) catch |err| {
        mem_utils.free(alloc, card);
        return err;
    };
    if (rows.len == 0) return card;
    defer mem_utils.free(alloc, rows);
    defer mem_utils.free(alloc, card);
    return std.mem.concat(alloc, u8, &.{ card, rows });
}

fn writeImageBadges(
    writer: *std.Io.Writer,
    text: []const u8,
    images: []const types.ImageAttachment,
    linked: bool,
    locale: i18n.Locale,
) !void {
    var start: usize = 0;
    var search: usize = 0;
    while (std.mem.findScalarPos(u8, text, search, '[')) |pos| {
        search = pos + 1;
        const placeholder = image_attachments.matchImagePlaceholder(text, pos) orelse continue;
        const image = image_attachments.findById(images, placeholder.id) orelse continue;

        try writer.writeAll(text[start..pos]);
        try writer.writeAll(marker_style);
        if (linked and std.fs.path.isAbsolute(image.path)) {
            try image_attachments.writeImageBadge(writer, image.id, image.path, locale);
        } else {
            try i18n.ui_footer.format(writer, locale, .image_badge, .{image.id});
        }
        if (marker_style.len > 0) try writer.writeAll(restore_prompt_text_style);
        start = pos + placeholder.length;
        search = start;
    }
    try writer.writeAll(text[start..]);
}

fn renderSkillTokensForCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var pos: usize = 0;
    for (skill_tokens) |token| {
        try out.writer.writeAll(text[pos..token.raw_start]);
        try out.writer.writeAll(accent_style);
        try out.writer.writeAll(token.name);
        try out.writer.writeAll(restore_prompt_text_style);
        pos = token.raw_end;
    }
    try out.writer.writeAll(text[pos..]);
    return try out.toOwnedSlice();
}

// Dupes `content` into the row list.
fn appendRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
) !void {
    const dup = try mem_utils.dupe(alloc, content);
    errdefer mem_utils.free(alloc, dup);
    try rows.append(alloc, dup);
}

fn appendVisibleRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
    max_rows: ?usize,
) !void {
    if (max_rows) |limit| {
        if (limit == 0) return;
        if (rows.items.len == limit) {
            mem_utils.free(alloc, rows.orderedRemove(0));
        }
    }
    try appendRow(alloc, rows, content);
}

fn writeRowPrefix(writer: *std.Io.Writer, text_style: []const u8) !void {
    try writer.writeAll(marker_style);
    try writer.writeAll(user_turn_rail);
    try writer.writeAll(reset_style);
    try writer.writeByte(' ');
    try writer.writeAll(text_style);
}

const InlinePresentation = struct {
    hyperlink: ?[]const u8 = null,
    sgr: SgrState = .{},

    fn apply(self: *InlinePresentation, fragment: []const u8) void {
        var offset: usize = 0;
        while (std.mem.findScalarPos(u8, fragment, offset, 0x1b)) |start| {
            offset = display_width.ansiSequenceEnd(fragment, start);
            const sequence = fragment[start..offset];
            if (std.mem.startsWith(u8, sequence, osc8_prefix) and std.mem.endsWith(u8, sequence, osc8_terminator)) {
                self.hyperlink = if (std.mem.eql(u8, sequence, osc8_close)) null else sequence;
            } else {
                self.sgr.apply(sequence);
            }
        }
    }
};

// Wraps `text` onto rows and repeats the rail so adjacent rows stay connected.
fn collectLogicalLinesWithFirstPrefix(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    row_buf: *std.Io.Writer.Allocating,
    text: []const u8,
    window: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
    text_style: []const u8,
) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try build_checkpoint.tick(checkpoint);
        var inline_style: InlinePresentation = .{};
        var remaining = line;
        if (remaining.len == 0) {
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, text_style);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
            continue;
        }
        while (remaining.len > 0) {
            const c = rowCut(remaining, window);
            try build_checkpoint.consume(checkpoint, c.next);
            const fragment = remaining[0..c.end];
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, text_style);
            if (inline_style.sgr.isActive()) {
                var opens: [64]u8 = undefined;
                try row_buf.writer.writeAll(opens[0..inline_style.sgr.writeOpens(&opens)]);
            }
            if (inline_style.hyperlink) |opener| try row_buf.writer.writeAll(opener);
            try row_buf.writer.writeAll(fragment);
            inline_style.apply(fragment);
            if (inline_style.hyperlink != null) try row_buf.writer.writeAll(osc8_close);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
            remaining = remaining[c.next..];
        }
    }
}

test "minimum-width prompt wrapping remains interruptible" {
    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 8 * 1024);
    defer alloc.free(text);
    @memset(text, 'x');
    var probe = Probe{};
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&probe, Probe.pending);

    try std.testing.expectError(
        error.InputPending,
        buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
            alloc,
            text,
            &.{},
            2,
            &.{},
            &checkpoint,
            .en,
        ),
    );
}

fn countRows(card: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len > 0) count += 1;
    }
    return count;
}

// Visible prompt text of one emitted row, without the rail slot and reset.
fn rowText(row: []const u8) []const u8 {
    const rail = std.mem.find(u8, row, user_turn_rail).?;
    const start = rail + user_turn_rail.len + reset_style.len + 1;
    return row[start .. row.len - reset_style.len];
}

fn cardRows(alloc: std.mem.Allocator, card: []const u8) !std.ArrayList([]const u8) {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(alloc);
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |row| {
        if (row.len > 0) try rows.append(alloc, row);
    }
    return rows;
}

test "submitted CJK prompt fills every row to the terminal edge" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const text = "中文测试" ** 15;

    const card = try buildUserPromptCard(alloc, text, &.{}, 60, .en);
    defer alloc.free(card);
    var rows = try cardRows(alloc, card);
    defer rows.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    try std.testing.expectEqual(@as(usize, 60), display_width.visibleWidthIgnoringAnsi(rows.items[0]));
    try std.testing.expectEqual(@as(usize, 60), display_width.visibleWidthIgnoringAnsi(rows.items[1]));
    try std.testing.expectEqual(@as(usize, 6), display_width.visibleWidthIgnoringAnsi(rows.items[2]));
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (rows.items) |row| try joined.appendSlice(alloc, rowText(row));
    try std.testing.expectEqualStrings(text, joined.items);
}

test "submitted mixed CJK and ASCII prompt keeps ASCII words whole" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "中文pytest输出测试", &.{}, 11, .en);
    defer alloc.free(card);
    var rows = try cardRows(alloc, card);
    defer rows.deinit(alloc);

    try std.testing.expectEqualStrings("中文", rowText(rows.items[0]));
    try std.testing.expect(std.mem.startsWith(u8, rowText(rows.items[1]), "pytest"));
    for (rows.items) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 11);

    const spaced = try buildUserPromptCard(alloc, "運行 pytest 然后 检查 output", &.{}, 14, .en);
    defer alloc.free(spaced);
    var spaced_rows = try cardRows(alloc, spaced);
    defer spaced_rows.deinit(alloc);
    for (spaced_rows.items) |row| {
        const fragment = rowText(row);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 14);
        try std.testing.expect(!std.mem.startsWith(u8, fragment, " "));
        if (std.mem.find(u8, fragment, "pyt")) |_| try std.testing.expect(std.mem.find(u8, fragment, "pytest") != null);
        if (std.mem.find(u8, fragment, "out")) |_| try std.testing.expect(std.mem.find(u8, fragment, "output") != null);
    }
}

test "submitted CJK prompt never starts a row with closing punctuation" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "中文测试，后续。结束", &.{}, 10, .en);
    defer alloc.free(card);
    var rows = try cardRows(alloc, card);
    defer rows.deinit(alloc);

    try std.testing.expectEqualStrings("中文测", rowText(rows.items[0]));
    try std.testing.expect(std.mem.startsWith(u8, rowText(rows.items[1]), "试，"));
    for (rows.items) |row| {
        const fragment = rowText(row);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 10);
        try std.testing.expect(!std.mem.startsWith(u8, fragment, "，"));
        try std.testing.expect(!std.mem.startsWith(u8, fragment, "。"));
    }

    const opening = try buildUserPromptCard(alloc, "中文（测试）后续", &.{}, 8, .en);
    defer alloc.free(opening);
    var opening_rows = try cardRows(alloc, opening);
    defer opening_rows.deinit(alloc);
    try std.testing.expectEqualStrings("中文", rowText(opening_rows.items[0]));
    for (opening_rows.items) |row| try std.testing.expect(!std.mem.endsWith(u8, rowText(row), "（"));
}

test "submitted prompt rows cap at the readable measure on wide terminals" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const measure = assistant_wrap.readable_measure_cells;
    const rail_cells = 2;

    const exact_ascii = "a" ** measure;
    const exact = try buildUserPromptCard(alloc, exact_ascii, &.{}, 170, .en);
    defer alloc.free(exact);
    try std.testing.expectEqual(@as(usize, 1), countRows(exact));
    try std.testing.expectEqual(measure + rail_cells, display_width.visibleWidthIgnoringAnsi(exact));

    const over = try buildUserPromptCard(alloc, exact_ascii ++ "a", &.{}, 170, .en);
    defer alloc.free(over);
    var over_rows = try cardRows(alloc, over);
    defer over_rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), over_rows.items.len);
    try std.testing.expectEqual(measure + rail_cells, display_width.visibleWidthIgnoringAnsi(over_rows.items[0]));
    try std.testing.expectEqualStrings("a", rowText(over_rows.items[1]));

    const exact_cjk = "中文" ** (measure / 4);
    const cjk = try buildUserPromptCard(alloc, exact_cjk, &.{}, 170, .en);
    defer alloc.free(cjk);
    try std.testing.expectEqual(@as(usize, 1), countRows(cjk));
    const cjk_over = try buildUserPromptCard(alloc, exact_cjk ++ "中", &.{}, 170, .en);
    defer alloc.free(cjk_over);
    try std.testing.expectEqual(@as(usize, 2), countRows(cjk_over));

    const prose = try buildUserPromptCard(alloc, "measure the readable width " ** 12, &.{}, 170, .en);
    defer alloc.free(prose);
    var prose_rows = try cardRows(alloc, prose);
    defer prose_rows.deinit(alloc);
    try std.testing.expect(prose_rows.items.len > 1);
    for (prose_rows.items) |row| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= measure + rail_cells);

    // Below the measure, the terminal edge still governs.
    const edge = try buildUserPromptCard(alloc, exact_ascii, &.{}, measure + rail_cells - 1, .en);
    defer alloc.free(edge);
    try std.testing.expectEqual(@as(usize, 2), countRows(edge));
}

test "too-narrow prompt rows advance one whole display unit at a time" {
    setStyle(false, null);
    const alloc = std.testing.allocator;

    const card = try buildUserPromptCard(alloc, "中e\u{301}文", &.{}, 3, .en);
    defer alloc.free(card);
    try std.testing.expect(std.unicode.utf8ValidateSlice(card));
    var rows = try cardRows(alloc, card);
    defer rows.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    try std.testing.expectEqualStrings("中", rowText(rows.items[0]));
    try std.testing.expectEqualStrings("e\u{301}", rowText(rows.items[1]));
    try std.testing.expectEqualStrings("文", rowText(rows.items[2]));
}

test "skill accents survive CJK prompt wrapping intact" {
    setStyle(false, null);
    defer setStyle(false, null);
    const alloc = std.testing.allocator;
    const text = "请用 $review 检查中文测试输出";
    const tokens = [_]visual_layout.SkillTokenSpan{.{
        .raw_start = "请用 ".len,
        .raw_end = "请用 $review".len,
        .name = "review",
        .path = "/tmp/review",
    }};

    const card = try buildUserPromptCardWithSkillTokens(alloc, text, &.{}, 12, &tokens, .en);
    defer alloc.free(card);
    try std.testing.expect(std.mem.find(u8, card, shared_theme.reirin_dark.user_card_accent_style ++ "review" ++ restore_prompt_text_style) != null);
    var rows = try cardRows(alloc, card);
    defer rows.deinit(alloc);
    for (rows.items) |row| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row) <= 12);
        try std.testing.expect(std.unicode.utf8ValidateSlice(row));
    }
}

test "terminal image badges balance hyperlinks across narrow card rows" {
    setStyle(false, null);
    const alloc = std.testing.allocator;
    const images = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/x.png"),
        .media_type = @constCast("image/png"),
    }};

    const card = try buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
        alloc,
        "AA [Image #1] ZZZ",
        &images,
        7,
        &.{},
        null,
        .en,
    );
    defer alloc.free(card);

    var style_sample = try vt_emulator.Grid.init(alloc, 1, 1);
    defer style_sample.deinit();
    try style_sample.feed(marker_style);
    try style_sample.feed("x");
    const badge_foreground = style_sample.cellAt(1, 1).?.style.fg;

    var linked_cells: usize = 0;
    var rows = std.mem.splitScalar(u8, card, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        try std.testing.expectEqual(
            std.mem.count(u8, row, osc8_prefix) - std.mem.count(u8, row, osc8_close),
            std.mem.count(u8, row, osc8_close),
        );

        var grid = try vt_emulator.Grid.init(alloc, 80, 1);
        defer grid.deinit();
        try grid.feed(row);
        try std.testing.expectEqual(@as(u32, 0), grid.current_style.hyperlink_id);

        var col: u16 = 1;
        while (col <= grid.cols) : (col += 1) {
            const cell = grid.cellAt(1, col).?;
            if (cell.style.hyperlink_id != 0) {
                linked_cells += 1;
                try std.testing.expect(cell.style.fg.eql(badge_foreground));
                try std.testing.expectEqualStrings(
                    "file:///tmp/x.png",
                    grid.hyperlinkUrl(cell.style.hyperlink_id).?,
                );
            }
            if (cell.codepoint == '│' or cell.codepoint == 'Z' or cell.codepoint == 'A') {
                try std.testing.expectEqual(@as(u32, 0), cell.style.hyperlink_id);
                if (cell.codepoint != '│') try std.testing.expect(cell.style.fg.eql(.default));
            }
        }
    }
    try std.testing.expectEqual(@as(usize, "[Image 1]".len), linked_cells);
}

test "pending terminal card keeps only the visible tail rows" {
    const alloc = std.testing.allocator;
    const card = try buildUserPromptCardTailForTerminalPresentationInterruptible(
        alloc,
        "row0\nrow1\nrow2\nrow3\nrow4",
        &.{},
        80,
        &.{},
        2,
        null,
        .en,
    );
    defer alloc.free(card);

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, card, "\n"));
    try std.testing.expect(std.mem.find(u8, card, "row0") == null);
    try std.testing.expect(std.mem.find(u8, card, "row2") == null);
    try std.testing.expect(std.mem.find(u8, card, "row3") != null);
    try std.testing.expect(std.mem.find(u8, card, "row4") != null);
}
