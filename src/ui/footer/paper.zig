//! Display-cell layout and semantic ink for footer rows. All primitives can
//! write directly into the caller's frame buffer without a temporary row.
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const selection_motion = @import("selection_motion.zig");

const Writer = std.Io.Writer;
const Role = shared_theme.Role;
const widthOf = display_width.visibleWidth;
const value_gap = 2;
pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";
pub const sheet_inset = 2;

/// Bounded, single-line composer. Columns are zero-based offsets from the
/// left edge; construction is allocation-free and the caller owns the sink.
/// Plain text cannot issue terminal controls. Use `appendAnsi` only for
/// trusted, self-contained runs from another renderer (for example OSC 8).
pub const RowBuilder = struct {
    writer: *Writer,
    width: usize,
    column: usize = 0,
    right_margin: usize = 0,
    color: bool,

    pub fn init(writer: *Writer, width: usize) RowBuilder {
        return .{ .writer = writer, .width = width, .color = shared_theme.colorEnabled() };
    }

    pub fn edge(self: RowBuilder) usize {
        return self.width -| self.right_margin;
    }

    pub fn remaining(self: RowBuilder) usize {
        return self.edge() -| self.column;
    }

    pub fn inset(self: *RowBuilder, cols: usize) Writer.Error!void {
        try self.padToColumn(self.column +| cols);
    }

    pub fn padToColumn(self: *RowBuilder, col: usize) Writer.Error!void {
        const count = @min(col, self.edge()) -| self.column;
        try self.writer.splatByteAll(' ', count);
        self.column += count;
    }

    pub fn appendRole(self: *RowBuilder, role: Role, text: []const u8) Writer.Error!void {
        try self.appendRawStyle(shared_theme.roleStyle(role), text);
    }

    pub fn appendRawStyle(self: *RowBuilder, sgr: []const u8, text: []const u8) Writer.Error!void {
        try self.appendFitted(sgr, text, self.remaining(), false);
    }

    pub fn appendEllipsized(self: *RowBuilder, role: Role, text: []const u8, max_cols: usize) Writer.Error!void {
        try self.appendEllipsizedRaw(shared_theme.roleStyle(role), text, max_cols);
    }

    pub fn appendEllipsizedRaw(self: *RowBuilder, sgr: []const u8, text: []const u8, max_cols: usize) Writer.Error!void {
        try self.appendFitted(sgr, text, max_cols, true);
    }

    fn appendFitted(self: *RowBuilder, sgr: []const u8, text: []const u8, max_cols: usize, ellipsize: bool) Writer.Error!void {
        const limit = @min(max_cols, self.remaining());
        if (limit == 0 or text.len == 0) return;
        var fit = fitText(text, limit);
        const clipped = ellipsize and fit.end < text.len;
        if (clipped) fit = fitText(text, limit - 1);
        if (fit.end == 0 and !clipped) return;
        const styled = self.color and sgr.len != 0;
        if (styled) try self.writer.writeAll(sgr);
        const prefix = text[0..fit.end];
        if (fit.has_control) try writePlain(self.writer, prefix) else try self.writer.writeAll(prefix);
        if (clipped) try self.writer.writeAll("…");
        if (styled) try self.writer.writeAll(reset_style);
        self.column += fit.cells + @intFromBool(clipped);
    }

    /// Takes a balanced, pre-rendered ANSI run whole or not at all. A clip
    /// inside an OSC 8 run could otherwise leave the following cells linked.
    pub fn appendAnsi(self: *RowBuilder, sgr: []const u8, text: []const u8) Writer.Error!void {
        const cells = display_width.visibleWidthIgnoringAnsi(text);
        if (cells == 0 or cells > self.remaining()) return;
        const styled = self.color and sgr.len != 0;
        if (styled) try self.writer.writeAll(sgr);
        if (self.color) try self.writer.writeAll(text) else try shared_theme.writeWithoutColor(self.writer, text);
        if (styled) try self.writer.writeAll(reset_style);
        self.column += cells;
    }

    fn repeat(self: *RowBuilder, sgr: []const u8, comptime glyph: []const u8, count: usize) Writer.Error!void {
        // All repeated paper glyphs are one cell.
        const cells = @min(count, self.remaining());
        if (cells == 0) return;
        const styled = self.color and sgr.len != 0;
        if (styled) try self.writer.writeAll(sgr);
        try self.writer.splatBytesAll(glyph, cells);
        if (styled) try self.writer.writeAll(reset_style);
        self.column += cells;
    }

    /// Ends the row without padding its unused columns or emitting a newline.
    pub fn finish(self: RowBuilder) void {
        std.debug.assert(self.column <= self.width);
    }
};

const Fit = struct { end: usize = 0, cells: usize = 0, has_control: bool = false };

fn fitText(text: []const u8, max_cols: usize) Fit {
    var fit: Fit = .{};
    while (fit.end < text.len) {
        const len = controlLen(text, fit.end);
        const unit: display_width.DisplayUnit = if (len > 0)
            .{ .byte_len = len, .cell_width = @intFromBool(text[fit.end] != 0x1b) }
        else
            display_width.displayUnitAt(text, fit.end);
        if (unit.cell_width > max_cols - fit.cells) break;
        fit.end += unit.byte_len;
        fit.cells += unit.cell_width;
        fit.has_control = fit.has_control or len > 0;
    }
    return fit;
}

fn controlLen(text: []const u8, at: usize) usize {
    const byte = text[at];
    if (byte == 0x1b) return @max(display_width.ansiSequenceEnd(text, at) - at, 1);
    if (byte < 0x20 or byte == 0x7f) return 1;
    if (byte == 0xc2 and at + 1 < text.len and text[at + 1] >= 0x80 and text[at + 1] <= 0x9f) return 2;
    return 0;
}

fn writePlain(writer: *Writer, text: []const u8) Writer.Error!void {
    var start: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const len = controlLen(text, at);
        if (len == 0) {
            at += 1;
            continue;
        }
        try writer.writeAll(text[start..at]);
        if (text[at] != 0x1b) try writer.writeByte(' ');
        at += len;
        start = at;
    }
    try writer.writeAll(text[start..]);
}

pub const InlineBadge = struct {
    pub const Kind = enum { active_tab, inactive_tab, tag, attachment, diff_add, diff_del, accent_chip };

    kind: Kind,
    text: []const u8,

    pub fn style(kind: Kind) []const u8 {
        return switch (kind) {
            .active_tab, .accent_chip => shared_theme.roleStyle(.accent),
            .inactive_tab, .tag => shared_theme.roleStyle(.muted),
            .attachment => shared_theme.roleStyle(.secondary),
            .diff_add => shared_theme.current().diff_added_marker_fallback,
            .diff_del => shared_theme.current().diff_removed_marker_fallback,
        };
    }

    fn cells(self: InlineBadge) usize {
        if (self.text.len == 0) return 0;
        return widthOf(self.text) + if (self.kind == .active_tab) @as(usize, 2) else 0;
    }

    pub fn write(self: InlineBadge, row: *RowBuilder) Writer.Error!void {
        return self.writeStyled(row, style(self.kind));
    }

    pub fn writeStyled(self: InlineBadge, row: *RowBuilder, sgr: []const u8) Writer.Error!void {
        if (self.text.len == 0 or self.cells() > row.remaining()) return;
        // The brackets mark the active tab even with no foreground color.
        if (self.kind == .active_tab) try row.appendRawStyle(sgr, "[");
        try row.appendRawStyle(sgr, self.text);
        if (self.kind == .active_tab) try row.appendRawStyle(sgr, "]");
    }
};

pub const FolioHeader = struct {
    title: []const u8,
    title_role: Role = .primary,
    count_text: ?[]const u8 = null,
    badge: ?InlineBadge = null,
    tabs: []const []const u8 = &.{},
    active_tab: ?usize = null,
    filter_query: ?[]const u8 = null,
    meta: ?[]const u8 = null,
    /// Optional `panel_reveal` ink wash for opening or switching catalog tabs.
    reveal: selection_motion.PanelReveal = .{},
    /// When only the header and the first body row fit, keep the title and
    /// active filter; counts, tabs and scroll position are expendable.
    cramped: bool = false,

    pub fn write(self: FolioHeader, row: *RowBuilder) Writer.Error!void {
        const start = row.column;
        const room = row.remaining();
        const filter = self.filter_query orelse "";
        const has_filter = self.filter_query != null and room >= (if (filter.len == 0) @as(usize, 3) else 5);
        // The filter can take up to half the measure. An empty, active
        // filter still shows its slash so it differs from an unfocused row.
        const query_budget = if (has_filter) @min(room / 2, fitText(filter, room).cells + 1) else 0;
        const title_budget = room -| if (has_filter) value_gap + query_budget else 0;
        const title_fits = fitText(self.title, title_budget).end == self.title.len;
        var title_sgr_buf: [selection_motion.Tint.buf_len]u8 = undefined;
        const title_sgr = self.reveal.style(&title_sgr_buf, shared_theme.roleStyle(self.title_role));
        try row.appendEllipsizedRaw(title_sgr, self.title, title_budget);
        if (has_filter) {
            if (row.column > start) try row.inset(value_gap);
            try row.appendRole(.muted, "/");
            try row.appendEllipsized(.primary, filter, row.remaining());
        }
        if (self.cramped) return;

        const meta = self.meta orelse "";
        const meta_cols = widthOf(meta);
        const keep_meta = meta_cols > 0 and meta_cols + value_gap <= row.remaining();
        const saved_margin = row.right_margin;
        if (keep_meta) row.right_margin += meta_cols + value_gap;
        if (title_fits) {
            const active = self.active_tab orelse self.tabs.len;
            const active_cols = if (active < self.tabs.len) badgeCells(.{ .kind = .active_tab, .text = self.tabs[active] }) else 0;
            const active_reserve = if (active_cols <= row.remaining()) active_cols else 0;
            row.right_margin += active_reserve;
            if (self.count_text) |count| try appendHeaderBadge(row, .{ .kind = .tag, .text = count }, .{});
            if (self.badge) |badge| try appendHeaderBadge(row, badge, .{});
            row.right_margin -= active_reserve;
            for (self.tabs, 0..) |tab, index| {
                const is_active = index == active;
                const badge = InlineBadge{ .kind = if (is_active) .active_tab else .inactive_tab, .text = tab };
                const reserve = if (index < active) active_reserve else 0;
                if (badgeCells(badge) + reserve > row.remaining()) continue;
                try appendHeaderBadge(row, badge, if (is_active) self.reveal else .{});
            }
        }
        row.right_margin = saved_margin;
        if (keep_meta) {
            try row.padToColumn(row.edge() - meta_cols);
            var meta_sgr_buf: [selection_motion.Tint.buf_len]u8 = undefined;
            const meta_sgr = self.reveal.style(&meta_sgr_buf, shared_theme.roleStyle(.muted));
            try row.appendRawStyle(meta_sgr, meta);
        }
    }

    fn badgeCells(badge: InlineBadge) usize {
        return if (badge.text.len > 0) badge.cells() + value_gap else 0;
    }

    fn appendHeaderBadge(row: *RowBuilder, badge: InlineBadge, reveal: selection_motion.PanelReveal) Writer.Error!void {
        if (badge.text.len == 0 or badgeCells(badge) > row.remaining()) return;
        try row.inset(value_gap);
        var sgr_buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try badge.writeStyled(row, reveal.style(&sgr_buf, InlineBadge.style(badge.kind)));
    }
};

pub const QuietRule = struct {
    pub const Kind = enum { solid, dotted, inset, labeled };
    width: usize,
    kind: Kind = .solid,
    label: ?[]const u8 = null,

    pub fn write(self: QuietRule, writer: *Writer) Writer.Error!void {
        var row: RowBuilder = .init(writer, self.width);
        const sgr = shared_theme.roleStyle(.border);
        switch (self.kind) {
            .solid => try row.repeat(sgr, "─", row.remaining()),
            .dotted => try row.repeat(sgr, "┄", row.remaining()),
            .inset => {
                row.right_margin = sheet_inset;
                try row.inset(sheet_inset);
                try row.repeat(sgr, "─", row.remaining());
            },
            .labeled => {
                if (self.label) |label| {
                    if (label.len > 0 and row.remaining() >= 5) {
                        try row.appendRole(.border, "─ ");
                        try row.appendEllipsized(.border, label, row.remaining() - 2);
                        try row.appendRole(.border, " ");
                    }
                }
                try row.repeat(sgr, "─", row.remaining());
            },
        }
        row.finish();
    }

    pub fn compose(self: QuietRule, alloc: std.mem.Allocator) Writer.Error!std.ArrayList(u8) {
        var out: Writer.Allocating = .init(alloc);
        defer out.deinit();
        try self.write(&out.writer);
        return out.toArrayList();
    }
};

pub const SelectionRow = struct {
    pub const caret = "❯";
    pub const caret_cells = 2;

    label: []const u8 = "",
    description: []const u8 = "",
    description_column: ?usize = null,
    meta: []const u8 = "",
    prefix: []const u8 = "",
    active_mark: bool = false,
    selected: bool = false,
    tint: selection_motion.Tint = .{},
    row_index: ?usize = null,
    diffuse_caret: bool = false,
    label_role: Role = .secondary,
    selected_style: ?[]const u8 = null,

    pub fn labelStyle(self: SelectionRow, buf: *[selection_motion.Tint.buf_len]u8) []const u8 {
        const selected_style = self.selected_style orelse shared_theme.current().selected_completion_style;
        if (self.selected) return self.tint.style(buf, selected_style);
        const resting = shared_theme.roleStyle(self.label_role);
        return if (self.row_index) |index| self.tint.departingStyle(buf, index, selected_style, resting) else resting;
    }

    /// Paints only the focus cell, for rows with an existing connector gutter.
    pub fn writeCaret(self: SelectionRow, row: *RowBuilder) Writer.Error!void {
        if (!self.selected) return row.inset(1);
        if (!row.color) return row.appendRawStyle("", caret);
        if (self.diffuse_caret) {
            var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
            try row.appendRawStyle(self.tint.style(&style_buf, shared_theme.roleStyle(.accent)), caret);
        } else {
            var caret_buf: [32]u8 = undefined;
            try row.appendRawStyle(self.tint.caretStyle(&caret_buf), caret);
        }
    }

    /// Also usable on a composite or wrapped row whose label is painted by
    /// another renderer; continuation rows own their own indentation.
    pub fn writeLead(self: SelectionRow, row: *RowBuilder) Writer.Error!void {
        try self.writeCaret(row);
        try row.inset(1);
        if (self.active_mark) try row.appendRole(.secondary, "● ");
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try row.appendRawStyle(self.labelStyle(&buf), self.prefix);
    }

    pub fn write(self: SelectionRow, row: *RowBuilder) Writer.Error!void {
        try self.writeLead(row);
        const meta_cols = widthOf(self.meta);
        const label_cols = fitText(self.label, row.remaining()).cells;
        const keep_meta = meta_cols > 0 and meta_cols + value_gap + @min(label_cols, 24) <= row.remaining();
        const margin = row.right_margin;
        if (keep_meta) row.right_margin += meta_cols + value_gap;
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        const sgr = self.labelStyle(&buf);
        const label_budget = if (self.description_column) |col| @min(row.remaining(), col -| row.column -| 1) else row.remaining();
        try row.appendFitted(sgr, self.label, label_budget, true);
        if (self.description.len > 0) {
            const desc_col = @max(row.column + value_gap, self.description_column orelse 0);
            if (desc_col < row.edge()) {
                try row.padToColumn(desc_col);
                try row.appendEllipsized(.muted, self.description, row.remaining());
            }
        }
        row.right_margin = margin;
        if (keep_meta) {
            try row.padToColumn(row.edge() - meta_cols);
            try row.appendRole(.muted, self.meta);
        }
    }
};

pub const KeyHintRail = struct {
    pub const KeyGroup = struct {
        key: []const u8,
        action: []const u8 = "",

        pub fn fromText(text: []const u8) KeyGroup {
            const split = std.mem.findScalar(u8, text, ' ') orelse return .{ .key = text };
            return .{ .key = text[0..split], .action = std.mem.trimStart(u8, text[split..], " ") };
        }

        fn cells(self: KeyGroup, keys_only: bool) usize {
            return widthOf(self.key) + if (keys_only or self.action.len == 0) @as(usize, 0) else 1 + widthOf(self.action);
        }
    };

    pub const Right = struct {
        text: []const u8,
        kind: enum { counter, danger, ring } = .counter,
    };

    pub const normal_gap = 5;
    pub const narrow_gap = 2;
    pub const max_groups = 12;

    groups: []const KeyGroup = &.{},
    /// Groups are listed most important first unless `drop_leading` is set.
    drop_leading: bool = false,
    /// Preserve these groups' keys before shedding them on very narrow rows.
    keep: usize = 1,
    right: ?Right = null,

    pub fn write(self: KeyHintRail, row: *RowBuilder) Writer.Error!void {
        var groups = self.groups;
        var gap: usize = narrow_gap;
        var keys_only = false;
        var width: usize = 0;
        while (groups.len > 0) {
            width = groupsWidth(groups, narrow_gap, keys_only);
            const wide = width + (normal_gap - narrow_gap) * (groups.len - 1);
            if (wide <= row.remaining()) {
                gap = normal_gap;
                width = wide;
                break;
            }
            if (width <= row.remaining()) break;
            if (!keys_only and groups.len <= self.keep) {
                keys_only = true;
            } else {
                groups = if (self.drop_leading) groups[1..] else groups[0 .. groups.len - 1];
                width = 0;
            }
        }
        for (groups, 0..) |group, index| {
            if (index > 0) try row.inset(gap);
            try row.appendRole(.secondary, group.key);
            if (!keys_only and group.action.len > 0) {
                try row.inset(1);
                try row.appendRole(.muted, group.action);
            }
        }
        if (self.right) |right| {
            if (width == 0 or row.remaining() >= narrow_gap + widthOf(right.text)) _ = try writeRight(row, right);
        }
    }

    /// For status rails whose left half is a pre-fitted value rather than keys.
    pub fn writeRight(row: *RowBuilder, right: Right) Writer.Error!bool {
        const cols = widthOf(right.text);
        if (cols == 0 or cols > row.remaining()) return false;
        try row.padToColumn(row.edge() - cols);
        try row.appendRole(switch (right.kind) {
            .counter => .muted,
            .danger => .warning,
            .ring => .accent,
        }, right.text);
        return true;
    }

    fn groupsWidth(groups: []const KeyGroup, gap: usize, keys_only: bool) usize {
        var cells = gap * (groups.len -| 1);
        for (groups) |group| cells += group.cells(keys_only);
        return cells;
    }

    /// Existing localized catalogs separate groups with two or more spaces.
    /// Each variant retains its own semantics; use the widest fitting variant.
    pub fn writeVariants(row: *RowBuilder, variants: []const []const u8) Writer.Error!void {
        var groups: [max_groups]KeyGroup = undefined;
        for (variants, 0..) |text, index| {
            const parsed = parseGroups(text, &groups);
            if (groupsWidth(parsed, narrow_gap, false) <= row.remaining() or index + 1 == variants.len) {
                try (KeyHintRail{ .groups = parsed, .keep = parsed.len, .drop_leading = true }).write(row);
                return;
            }
        }
    }

    pub fn parseGroups(text: []const u8, out: *[max_groups]KeyGroup) []const KeyGroup {
        var rest = std.mem.trimStart(u8, text, " ");
        var count: usize = 0;
        while (rest.len > 0 and count < out.len) : (count += 1) {
            const end = std.mem.find(u8, rest, "  ") orelse rest.len;
            out[count] = .fromText(rest[0..end]);
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
        return out[0..count];
    }
};

pub const InlineCallout = struct {
    pub const Tone = enum { muted, info, warning, err };
    tone: Tone = .muted,
    text: []const u8,
    /// Optional 1-cell glyph replacing the leading tone marker (for live
    /// loading spinners at `.subtle`/`.full` while keeping identical geometry).
    glyph_override: ?[]const u8 = null,

    pub const inset_cells = sheet_inset;
    pub const glyph_cells = 2;

    pub fn write(self: InlineCallout, row: *RowBuilder) Writer.Error!void {
        try row.inset(inset_cells);
        try self.writeInline(row);
    }

    /// Keeps an inline callout adjacent to its choice instead of adding a row.
    pub fn writeInline(self: InlineCallout, row: *RowBuilder) Writer.Error!void {
        if (row.remaining() <= glyph_cells or self.text.len == 0) return;
        const role: Role = switch (self.tone) {
            .muted => .muted,
            .info => .secondary,
            .warning => .warning,
            .err => .err,
        };
        if (self.glyph_override) |glyph| {
            try row.appendRole(.accent, glyph);
            try row.appendRole(role, " ");
        } else {
            try row.appendRole(role, switch (self.tone) {
                .muted, .info => "· ",
                .warning => "! ",
                .err => "⊘ ",
            });
        }
        try row.appendEllipsized(role, self.text, row.remaining());
    }
};

pub const CompactMeter = struct {
    width: usize,
    filled_halves: usize,
    edge_style: ?[]const u8 = null,

    pub fn write(self: CompactMeter, row: *RowBuilder) Writer.Error!void {
        const cells = @min(self.width, row.remaining());
        const halves = @min(self.filled_halves, cells *| 2);
        const filled = halves / 2;
        const half = halves % 2;
        const fill = shared_theme.roleStyle(.primary);
        try row.repeat(fill, "━", filled);
        try row.repeat(fill, "╸", half);
        var empty = cells - filled - half;
        if (self.edge_style) |sgr| {
            if (empty > 0) {
                try row.appendRawStyle(sgr, "━");
                empty -= 1;
            }
        }
        try row.repeat(shared_theme.roleStyle(.muted), "░", empty);
    }
};

test "paper row builder clips whole cells and respects both margins" {
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    var row: RowBuilder = .init(&out, 8);
    row.color = false;
    row.right_margin = 1;
    try row.inset(2);
    try row.appendRole(.primary, "界x");
    try row.padToColumn(6);
    try row.appendEllipsized(.secondary, "abc", 3);
    row.finish();
    try std.testing.expectEqualStrings("  界x …", out.buffered());
}

test "paper folio header keeps the live filter on cramped rows" {
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    var row: RowBuilder = .init(&out, 24);
    row.color = false;
    try row.inset(2);
    try (FolioHeader{ .title = "Sessions", .filter_query = "界a", .meta = "2–6", .count_text = "8", .cramped = true }).write(&row);
    try std.testing.expectEqualStrings("  Sessions  /界a", out.buffered());

    out.end = 0;
    row.column = 0;
    try (FolioHeader{ .title = "Model", .tabs = &.{ "All", "API" }, .active_tab = 1, .meta = "20%" }).write(&row);
    try std.testing.expectEqualStrings("Model  All  [API]    20%", out.buffered());
}

test "paper quiet rule styles a labeled hairline to the requested width" {
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    try (QuietRule{ .width = 13, .kind = .labeled, .label = "Review" }).write(&out);
    try std.testing.expectEqual(@as(usize, 13), display_width.visibleWidthIgnoringAnsi(out.buffered()));
    try std.testing.expect(std.mem.find(u8, out.buffered(), "Review") != null);
    if (shared_theme.colorEnabled()) try std.testing.expect(std.mem.startsWith(u8, out.buffered(), shared_theme.roleStyle(.border)));
}

test "paper selection row keeps the focus caret and sheds metadata atomically" {
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    var row: RowBuilder = .init(&out, 13);
    row.color = false;
    try row.inset(2);
    try (SelectionRow{ .selected = true, .prefix = "1. ", .active_mark = true, .label = "Ship", .meta = "10%" }).write(&row);
    try std.testing.expectEqualStrings("  ❯ ● 1. Ship", out.buffered());
}

test "paper key rail tightens gaps before shedding low priority groups" {
    const groups: []const KeyHintRail.KeyGroup = &.{ .{ .key = "enter", .action = "open" }, .{ .key = "esc", .action = "back" }, .{ .key = "?", .action = "help" } };
    for ([_]struct { cols: usize, text: []const u8 }{
        .{ .cols = 36, .text = "  enter open     esc back     ? help" },
        .{ .cols = 30, .text = "  enter open  esc back  ? help" },
        .{ .cols = 22, .text = "  enter open  esc back" },
    }) |case| {
        var buf: [128]u8 = undefined;
        var out: Writer = .fixed(&buf);
        var row: RowBuilder = .init(&out, case.cols);
        row.color = false;
        try row.inset(2);
        try (KeyHintRail{ .groups = groups }).write(&row);
        try std.testing.expectEqualStrings(case.text, out.buffered());
    }
}

test "paper no color narrow rows retain meaningful glyphs without escape bytes" {
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    var row: RowBuilder = .init(&out, 6);
    row.color = false;
    try (SelectionRow{ .selected = true, .label = "界界界", .meta = "10%" }).write(&row);
    try std.testing.expectEqualStrings("❯ 界…", out.buffered());
    out.end = 0;
    row.column = 0;
    try (CompactMeter{ .width = 6, .filled_halves = 5 }).write(&row);
    try std.testing.expectEqualStrings("━━╸░░░", out.buffered());
}
