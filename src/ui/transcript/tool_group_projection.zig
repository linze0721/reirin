const std = @import("std");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const ui_render = @import("../render.zig");
const code_highlight = @import("../../core/agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../../core/agent/presentation/code_highlight_languages.zig");
const code_action_presentation = @import("code_action_presentation.zig");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const i18n = @import("../../core/i18n/i18n.zig");

const TranscriptEntry = transcript_blocks.TranscriptEntry;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;

pub const Projection = struct {
    entry_actions: std.ArrayList(transcript_blocks.EntryRenderAction) = .empty,
    owned_overrides: std.ArrayList(OwnedOverride) = .empty,

    pub fn deinit(self: *Projection, alloc: std.mem.Allocator) void {
        for (self.owned_overrides.items) |owned| {
            mem_utils.free(alloc, owned.bytes);
            mem_utils.free(alloc, owned.line_provenance);
        }
        self.owned_overrides.deinit(alloc);
        self.entry_actions.deinit(alloc);
        self.* = undefined;
    }

    fn setOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        entry_index: usize,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        errdefer mem_utils.free(alloc, bytes);
        try self.owned_overrides.append(alloc, .{
            .bytes = bytes,
        });
        self.entry_actions.items[entry_index] = .{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } };
    }

    fn setOwnedGroup(self: *Projection, alloc: std.mem.Allocator, index: usize, group: GroupBlock) !void {
        errdefer mem_utils.free(alloc, group.lines);
        try self.setOwnedOverride(alloc, index, .tool_status, group.bytes);
        self.owned_overrides.items[self.owned_overrides.items.len - 1].line_provenance = group.lines;
        self.entry_actions.items[index].override.line_provenance = group.lines;
    }

    fn appendOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        errdefer mem_utils.free(alloc, bytes);
        try self.entry_actions.ensureUnusedCapacity(alloc, 1);
        try self.owned_overrides.append(alloc, .{
            .bytes = bytes,
        });
        self.entry_actions.appendAssumeCapacity(.{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } });
    }
};

const OwnedOverride = struct {
    bytes: []u8,
    line_provenance: []const transcript_blocks.LineProvenance = &.{},
};

const SummaryStyle = struct {
    locale: i18n.Locale = .en,
    marker_style: []const u8 = "",
    text_style: []const u8 = "",
    reset_style: []const u8 = "",
};

const ProjectionMode = enum { compact, expanded };

const category_labels = [_][]const u8{
    "read",
    "list",
    "write",
    "edit",
    "open",
    "command",
    "subagent",
    "browser",
    "desktop",
    "visual",
};
const command_category_index = 5;
const visual_category_index = 9;

const Summary = struct {
    total: usize = 0,
    categories: [category_labels.len]usize = @splat(0),
    failed: usize = 0,
    timed_out: usize = 0,
    denied: usize = 0,
    cancelled: usize = 0,
    completion_unreported: usize = 0,
    not_executed: usize = 0,
};

const PresentationGroup = struct {
    anchor_index: usize,
    status_indices: std.ArrayList(usize) = .empty,
    summary: Summary = .{},
    /// Compact code actions render their card as the header of this group.
    code_card_index: ?usize = null,

    fn deinit(self: *PresentationGroup, alloc: std.mem.Allocator) void {
        self.status_indices.deinit(alloc);
        self.* = undefined;
    }
};

fn categoryIndex(kind: types.ToolActivityKind) ?usize {
    return switch (kind) {
        .read => 0,
        .list => 1,
        .write => 2,
        .edit => 3,
        .open => 4,
        .visual => visual_category_index,
        .command => command_category_index,
        .subagent => 6,
        .desktop => 8,
        .ask => null,
    };
}

fn detailForEntry(
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    entry_id: u32,
) ?*const ToolDetailRecord {
    const index = detail_indices.get(entry_id) orelse return null;
    return &details[index];
}

fn toolStatusEntryId(entry: TranscriptEntry) ?u32 {
    return switch (entry) {
        .raw_bytes => |raw| if (raw.class == .tool_status) raw.id else null,
        else => null,
    };
}

fn skipSgrSequence(text: []const u8, index: *usize) bool {
    if (index.* + 2 > text.len or text[index.*] != 0x1b or text[index.* + 1] != '[') {
        return false;
    }
    var end = index.* + 2;
    while (end < text.len and (text[end] < 0x40 or text[end] > 0x7e)) : (end += 1) {}
    if (end == text.len or text[end] != 'm') return false;
    index.* = end + 1;
    return true;
}

fn rawStatusNamesAskTool(text: []const u8) bool {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const label = "● ask_user_question";
    if (!std.mem.startsWith(u8, text[index..], label)) return false;
    index += label.len;
    while (skipSgrSequence(text, &index)) {}
    return std.mem.eql(u8, text[index..], "") or
        std.mem.eql(u8, text[index..], "\n") or
        std.mem.eql(u8, text[index..], "\r\n");
}

fn statusNamesAsk(entry: TranscriptEntry, detail: ?*const ToolDetailRecord) bool {
    if (detail) |record| {
        return record.activity_kind == .ask or
            std.mem.eql(u8, record.tool_name, "ask_user_question");
    }
    return switch (entry) {
        .raw_bytes => |raw| rawStatusNamesAskTool(raw.bytes),
        else => false,
    };
}

fn isCodeActionCard(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return std.mem.eql(u8, record.tool_name, "code_action");
}

/// Ask rows never join a presentation group, never feed tool counts, and keep
/// their own row. A code_action card does the same unless compact projection
/// can fold it with its children through their shared group identity. Host
/// lifecycle rows (a turn handed to the background) keep their own row too:
/// their bytes are host prose, never a command phrase to split or highlight.
fn status_keeps_own_row(entry: TranscriptEntry, detail: ?*const ToolDetailRecord) bool {
    if (isHostLifecycleStatus(entry)) return true;
    if (isCodeActionCard(detail)) return true;
    return statusNamesAsk(entry, detail);
}

fn isHostLifecycleStatus(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.host_lifecycle_status,
        else => false,
    };
}

fn joinsCompactCodeBlock(detail: ?*const ToolDetailRecord, mode: ProjectionMode) bool {
    return mode == .compact and isCodeActionCard(detail) and detail.?.presentation_group_id != null;
}

fn isAttachedEntry(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.class == .command_output or raw.class == .diff_block,
        else => false,
    };
}

fn isTransparentCompactEntry(entry: TranscriptEntry) bool {
    if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) return true;
    return switch (entry) {
        .assistant_turn => |assistant| assistant.segments.text.items.len == 0,
        else => false,
    };
}

fn commandProcessFailed(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return switch (presentation) {
        .exit_code => |code| code != 0,
        .signal, .timed_out, .output_capture_failed => true,
    };
}

fn commandProcessTimedOut(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return presentation == .timed_out;
}

fn observeTool(summary: *Summary, detail: ?*const ToolDetailRecord) void {
    summary.total += 1;
    const record = detail orelse return;
    if (record.activity_kind) |kind| {
        if (categoryIndex(kind)) |index| summary.categories[index] += 1;
    }
    if (record.fallback_disposition) |disposition| {
        switch (disposition) {
            .completion_unreported => summary.completion_unreported += 1,
            .not_executed => summary.not_executed += 1,
        }
        return;
    }
    const process_failed = commandProcessFailed(record);
    const process_timed_out = commandProcessTimedOut(record);
    if (record.outcome) |outcome| {
        switch (outcome) {
            .completed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else if (process_failed)
                    summary.failed += 1;
            },
            .failed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else
                    summary.failed += 1;
            },
            .denied => summary.denied += 1,
            .cancelled => summary.cancelled += 1,
            .deferred => {},
        }
    }
}

/// Two cells separate each count or outcome from the one before it.
const summary_gap = "  ";

fn appendSegment(writer: *std.Io.Writer, count: usize, label: []const u8) !void {
    if (count == 0) return;
    try writer.print(summary_gap ++ "{d} {s}", .{ count, label });
}

fn canonicalStatusStart(text: []const u8) ?usize {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const markers = [_][]const u8{ "●", "■", "⊘", "↻" };
    const marker = for (markers) |candidate| {
        if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
    } else return null;
    index += marker.len;
    while (skipSgrSequence(text, &index)) {}
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return index;
}

/// Borrows the contiguous identity column of a canonical row. Styled names
/// that need materialization fall back to the full parser.
fn borrowedSubagentRowName(text: []const u8) ?[]const u8 {
    var index = canonicalStatusStart(text) orelse return null;
    const state = tool_presentation.SubagentRowState.fromGlyph(text[index..]) orelse return null;
    index += state.glyph().len;
    while (index < text.len and text[index] == ' ') : (index += 1) {}
    const end = std.mem.find(u8, text[index..], tool_presentation.subagent_row_gap) orelse return null;
    const name = text[index .. index + end];
    for (name) |byte| if (byte < 0x20) return null;
    return name;
}

fn normalizeCanonicalStatus(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    var index = canonicalStatusStart(text) orelse return null;

    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer mem_utils.deinitWriter(&out);
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    const phrase = trimCancellationFollowUp(std.mem.trim(u8, owned, " \t"));
    return if (phrase.len == 0) null else phrase;
}

fn trimCancellationFollowUp(phrase: []const u8) []const u8 {
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        const follow_up = i18n.ui_transcript.text(locale, .follow_up);
        if (std.mem.endsWith(u8, phrase, follow_up)) {
            return std.mem.trimEnd(u8, phrase[0 .. phrase.len - follow_up.len], " \t");
        }
    }
    return phrase;
}

/// One plain line of a status row: SGR and the canonical marker stripped.
/// Null when nothing printable remains. Slices borrow `scratch`.
pub fn plainStatusPhrase(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    if (try normalizeCanonicalStatus(scratch, text)) |phrase| return phrase;
    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer mem_utils.deinitWriter(&out);
    var index: usize = 0;
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    const phrase = trimCancellationFollowUp(std.mem.trim(u8, owned, " \t"));
    return if (phrase.len == 0) null else phrase;
}

fn isSubagentRecord(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return record.activity_kind == .subagent or std.mem.eql(u8, record.tool_name, "subagent");
}

/// A canonical subagent row (`● <glyph> <name>  <preview>  <meta>  <meta>`
/// followed by optional `  ⎿ ` answer lines), split for width fitting.
const SubagentRow = struct {
    glyph: []const u8,
    name: []const u8,
    preview: []const u8,
    meta: []const []const u8,
    answer: []const u8,

    fn parse(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !?SubagentRow {
        if (!isSubagentRecord(detail)) return null;
        const text = switch (entry) {
            .raw_bytes => |raw| raw.bytes,
            else => return null,
        };
        const head = try normalizeCanonicalStatus(scratch, text) orelse return null;
        const state = tool_presentation.SubagentRowState.fromGlyph(head) orelse return null;
        const after_glyph = std.mem.trimStart(u8, head[state.glyph().len..], " ");
        var columns = std.mem.splitSequence(u8, after_glyph, tool_presentation.subagent_row_gap);
        const name = columns.next() orelse return null;
        const preview = columns.next() orelse "";
        const meta_text = columns.rest();
        var meta: std.ArrayList([]const u8) = .empty;
        if (meta_text.len > 0) {
            var items = std.mem.splitSequence(u8, meta_text, tool_presentation.subagent_row_gap);
            while (items.next()) |item| try meta.append(scratch, item);
        }
        const newline = std.mem.findScalar(u8, text, '\n');
        const answer = if (newline) |at| std.mem.trimEnd(u8, text[at + 1 ..], " \t\r\n") else "";
        return .{ .glyph = state.glyph(), .name = name, .preview = preview, .meta = meta.items, .answer = answer };
    }

    /// Metadata dropped first on narrow widths: cost, model, tokens, elapsed.
    fn dropRank(item: []const u8) u8 {
        if (std.mem.startsWith(u8, item, "$") or std.mem.startsWith(u8, item, "<$")) return 0;
        if (std.mem.endsWith(u8, item, " tokens")) return 2;
        if (item.len > 0 and std.ascii.isDigit(item[0]) and std.mem.findScalar(u8, item, ':') != null) return 3;
        if (std.mem.endsWith(u8, item, " tool") or std.mem.endsWith(u8, item, " tools")) return 4;
        return 1;
    }

    /// `<glyph> <name>  <preview>  <meta>` fitted to `cols` after `prefix_cells`.
    /// The preview ellipsizes first (down to a few cells), then metadata
    /// items drop by rank. A running row's activity (first item) and a
    /// terminal reason never drop; the line clips as a last resort.
    fn format(self: SubagentRow, scratch: std.mem.Allocator, cols: u16, prefix_cells: usize) ![]const u8 {
        const running = std.mem.eql(u8, self.glyph, tool_presentation.SubagentRowState.running.glyph());
        const keep = try scratch.alloc(bool, self.meta.len);
        @memset(keep, true);
        const budget: usize = (@as(usize, cols) -| prefix_cells);
        const min_preview: usize = @min(display_width.visibleWidth(self.preview), 12);
        while (true) {
            const meta = try self.joinMeta(scratch, keep);
            const fixed = display_width.visibleWidth(self.glyph) + 1 + display_width.visibleWidth(self.name) +
                (if (meta.len > 0) 2 + display_width.visibleWidth(meta) else 0);
            const preview_room = budget -| (fixed + 2);
            if (preview_room >= min_preview or !self.dropOne(keep, running)) {
                const preview = if (self.preview.len == 0 or preview_room < 2)
                    ""
                else if (display_width.visibleWidth(self.preview) <= preview_room)
                    self.preview
                else
                    try std.fmt.allocPrint(scratch, "{s}…", .{std.mem.trimEnd(u8, display_width.prefixByWidth(self.preview, preview_room - 1), " ")});
                return std.fmt.allocPrint(scratch, "{s} {s}{s}{s}{s}{s}", .{
                    self.glyph,
                    self.name,
                    if (preview.len > 0) "  " else "",
                    preview,
                    if (meta.len > 0) "  " else "",
                    meta,
                });
            }
        }
    }

    fn joinMeta(self: SubagentRow, scratch: std.mem.Allocator, keep: []const bool) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(scratch);
        for (self.meta, keep) |item, kept| {
            if (!kept) continue;
            if (out.written().len > 0) try out.writer.writeAll(tool_presentation.subagent_row_gap);
            try out.writer.writeAll(item);
        }
        return out.written();
    }

    fn dropOne(self: SubagentRow, keep: []bool, running: bool) bool {
        var victim: ?usize = null;
        var victim_rank: u8 = std.math.maxInt(u8);
        for (self.meta, keep, 0..) |item, kept, index| {
            if (!kept or (running and index == 0)) continue;
            const rank = dropRank(item);
            // Terminal reasons (rank 1 on failed/cancelled rows) stay.
            if (rank == 1 and !running and self.meta.len == 1) continue;
            if (rank < victim_rank) {
                victim = index;
                victim_rank = rank;
            }
        }
        keep[victim orelse return false] = false;
        return true;
    }
};

/// Reuses the canonical row contract without interpreting task, result, or
/// metadata text as identity. Null means the row already has the right name
/// or is not a structured subagent row. The caller owns the returned bytes.
pub fn subagentRowWithName(
    alloc: std.mem.Allocator,
    text: []const u8,
    detail: *const ToolDetailRecord,
    name: []const u8,
) !?[]u8 {
    if (!isSubagentRecord(detail)) return null;
    if (borrowedSubagentRowName(text)) |existing| {
        if (std.mem.eql(u8, existing, name)) return null;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    const row = try SubagentRow.parse(scratch, .{ .raw_bytes = .{
        .id = detail.entry_id,
        .bytes = text,
    } }, detail) orelse return null;
    if (std.mem.eql(u8, row.name, name)) return null;
    const state = tool_presentation.SubagentRowState.fromGlyph(row.glyph).?;
    const head = try tool_presentation.formatSubagentRow(scratch, state, name, row.preview, row.meta);
    return if (row.answer.len > 0)
        try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ head, row.answer })
    else
        try mem_utils.dupe(alloc, head);
}

fn subagentStatusContinuation(
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
) ?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .subagent) return null;
    const text = switch (entry) {
        .raw_bytes => |raw| raw.bytes,
        else => return null,
    };
    const newline = std.mem.findScalar(u8, text, '\n') orelse return null;
    const continuation = std.mem.trim(u8, text[newline + 1 ..], " \t\r\n");
    return if (continuation.len == 0) null else continuation;
}

fn clipSummary(
    alloc: std.mem.Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= cols) return try mem_utils.dupe(alloc, text);
    if (cols == 0) return try mem_utils.dupe(alloc, "");
    if (cols == 1) return try mem_utils.dupe(alloc, "…");
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, cols - 1);
    const clipped = try std.fmt.allocPrint(alloc, "{s}…", .{prefix});
    // A cut inside a styled run can leave the final SGR open; close it so the
    // accent cannot bleed into whatever the terminal paints next.
    if (std.mem.find(u8, clipped, "\x1b") == null or std.mem.endsWith(u8, clipped, "\x1b[0m"))
        return clipped;
    defer mem_utils.free(alloc, clipped);
    return try std.fmt.allocPrint(alloc, "{s}\x1b[0m", .{clipped});
}

const StatToken = struct {
    /// Index of the sign character.
    start: usize,
    added: bool,
};

/// Diff counts exist only on write_file/edit_file status lines; every other
/// phrase can end in a coincidental " +N" / "-N" (for example `head -80`).
fn entryShowsDiffStats(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return std.mem.eql(u8, record.tool_name, "write_file") or
        std.mem.eql(u8, record.tool_name, "edit_file");
}

/// Matches a trailing " +N" or " -N" diff count in a plain status phrase.
fn trailingStatToken(text: []const u8) ?StatToken {
    var index = text.len;
    while (index > 0 and std.ascii.isDigit(text[index - 1])) : (index -= 1) {}
    if (index == text.len) return null;
    if (index < 2) return null;
    const sign = text[index - 1];
    if (sign != '+' and sign != '-') return null;
    if (text[index - 2] != ' ') return null;
    return .{ .start = index - 1, .added = sign == '+' };
}

/// Restore green/red styling on an expanded file edit's normalized diff counts.
fn accentTrailingDiffStats(
    alloc: std.mem.Allocator,
    text: []const u8,
) ![]u8 {
    const added_style = ui_render.diff_added_marker_style;
    const removed_style = ui_render.diff_removed_marker_style;
    if (added_style.len == 0 and removed_style.len == 0) return try mem_utils.dupe(alloc, text);
    const reset = "\x1b[0m";

    const last = trailingStatToken(text) orelse return try mem_utils.dupe(alloc, text);
    if (!last.added and last.start >= 2 and text[last.start - 2] == '/') {
        const before_slash = std.mem.trimEnd(u8, text[0 .. last.start - 2], " ");
        if (trailingStatToken(before_slash)) |first| {
            if (first.added) {
                return try std.fmt.allocPrint(alloc, "{s}{s}{s}{s} / {s}{s}{s}", .{
                    before_slash[0..first.start],
                    added_style,
                    before_slash[first.start..],
                    reset,
                    removed_style,
                    text[last.start..],
                    reset,
                });
            }
        }
    }
    const style = if (last.added) added_style else removed_style;
    if (style.len == 0) return try mem_utils.dupe(alloc, text);
    return try std.fmt.allocPrint(alloc, "{s}{s}{s}{s}", .{
        text[0..last.start],
        style,
        text[last.start..],
        reset,
    });
}

/// The folded tool summary uses a different marker from assistant prose.
const tool_row_marker = "▸";

fn applySummaryStyle(
    alloc: std.mem.Allocator,
    text: []const u8,
    style: SummaryStyle,
) ![]u8 {
    if (style.marker_style.len == 0 and
        style.text_style.len == 0 and
        style.reset_style.len == 0)
    {
        return try mem_utils.dupe(alloc, text);
    }

    const marker = tool_row_marker;
    if (!std.mem.startsWith(u8, text, marker)) return try mem_utils.dupe(alloc, text);
    var content_start = marker.len;
    const has_separator = content_start < text.len and text[content_start] == ' ';
    if (has_separator) content_start += 1;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.writeAll(style.marker_style);
    try out.writer.writeAll(marker);
    try out.writer.writeAll(style.reset_style);
    if (content_start < text.len) {
        if (has_separator) try out.writer.writeByte(' ');
        try out.writer.writeAll(style.text_style);
        try out.writer.writeAll(text[content_start..]);
        try out.writer.writeAll(style.reset_style);
    }
    return try out.toOwnedSlice();
}

/// Outcome counts as one atomic segment led by a state glyph, so a batch
/// with problems reads differently in grayscale and NO_COLOR too: `✗` when
/// any call failed, timed out, never ran or never reported, else `⊘` for
/// denied or cancelled calls. Empty when every call succeeded.
fn appendOutcomes(writer: *std.Io.Writer, summary: Summary, locale: i18n.Locale) !void {
    const failures = summary.completion_unreported + summary.not_executed + summary.timed_out + summary.failed;
    if (failures + summary.denied + summary.cancelled == 0) return;
    try writer.writeAll(summary_gap);
    try writer.writeAll(if (failures > 0) "✗" else "⊘");
    var first = true;
    for ([_]struct { count: usize, key: i18n.ui_transcript.Messages.Msg }{
        .{ .count = summary.completion_unreported, .key = .outcome_unreported },
        .{ .count = summary.not_executed, .key = .outcome_not_executed },
        .{ .count = summary.timed_out, .key = .timed_out },
        .{ .count = summary.failed, .key = .outcome_failed },
        .{ .count = summary.denied, .key = .outcome_denied },
        .{ .count = summary.cancelled, .key = .outcome_cancelled },
    }) |item| {
        if (item.count == 0) continue;
        try writer.print("{s}{d} {s}", .{ if (first) " " else summary_gap, item.count, i18n.ui_transcript.textFor(locale, item.key) });
        first = false;
    }
}

fn formatGroupHeader(
    alloc: std.mem.Allocator,
    summary: Summary,
    cols: u16,
    style: SummaryStyle,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.writeAll(tool_row_marker ++ " ");
    if (summary.total == 1) try i18n.ui_transcript.format(&out.writer, style.locale, .call_one, .{summary.total}) else try i18n.ui_transcript.format(&out.writer, style.locale, .call_many, .{summary.total});
    var emitted: [category_labels.len]bool = @splat(false);
    for (0..category_labels.len) |_| {
        var next_index: ?usize = null;
        for (summary.categories, 0..) |count, index| {
            if (count == 0 or emitted[index]) continue;
            if (next_index == null or count > summary.categories[next_index.?]) {
                next_index = index;
            }
        }
        const index = next_index orelse break;
        emitted[index] = true;
        const count = summary.categories[index];
        const label = i18n.ui_transcript.textFor(style.locale, if (index == command_category_index and count != 1) .commands else switch (index) {
            0 => .read,
            1 => .list,
            2 => .write,
            3 => .edit,
            4 => .open,
            5 => .command,
            6 => .subagent,
            7 => .browser,
            8 => .desktop,
            9 => .visual,
            else => unreachable,
        });
        try appendSegment(&out.writer, count, label);
    }
    try appendOutcomes(&out.writer, summary, style.locale);

    const plain = try out.toOwnedSlice();
    defer mem_utils.free(alloc, plain);
    const clipped = try clipSummary(alloc, plain, cols);
    defer mem_utils.free(alloc, clipped);
    return applySummaryStyle(alloc, clipped, style);
}

/// What one folded summary counts a call as. Read-only lookups split from
/// plain reads so a batch reads as "read 4 files, searched 2 times".
const FoldCategory = enum { read, search, edit, run, desktop, web, visual, subagent, other };

fn foldCategory(record: ?*const ToolDetailRecord) FoldCategory {
    const value = record orelse return .other;
    const name = value.tool_name;
    if (std.mem.eql(u8, name, "visual")) return .visual;
    if (std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "web_fetch")) return .web;
    if (std.mem.eql(u8, name, "grep_files") or std.mem.eql(u8, name, "glob_files")) return .search;
    return switch (value.activity_kind orelse return .other) {
        .read => .read,
        .list => .search,
        .write, .edit => .edit,
        .command => .run,
        .desktop => .desktop,
        .open => .web,
        .visual => .visual,
        .subagent => .subagent,
        .ask => .other,
    };
}

/// A live call still running; its row lives in the status band until it settles.
fn callUnsettled(record: ?*const ToolDetailRecord) bool {
    const value = record orelse return false;
    return value.origin == .live and value.outcome == null and value.fallback_disposition == null;
}

/// A running call's status entry stays lifecycle-pinned until it settles.
fn entryRunning(entry: TranscriptEntry, record: ?*const ToolDetailRecord) bool {
    const pinned = switch (entry) {
        .raw_bytes => |raw| raw.lifecycle_pinned,
        else => false,
    };
    return pinned and callUnsettled(record);
}

/// `1.2s`, `48s`, `2m05s`.
fn formatFoldDuration(buf: []u8, ms: u64) []const u8 {
    if (ms < 10_000) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ ms / 1000, (ms % 1000) / 100 }) catch unreachable;
    if (ms < 60_000) return std.fmt.bufPrint(buf, "{d}s", .{ms / 1000}) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ ms / 60_000, (ms % 60_000) / 1000 }) catch unreachable;
}

/// A batch faster than this shows no wall time: `0.1s` says nothing.
const min_fold_duration_ms: u64 = 1000;

/// Which parts of a folded summary fit, always in the order action,
/// outcome, duration. `primary` borrows the caller's action phrase.
const FoldedFit = struct {
    primary: []const u8,
    ellipsis: bool = false,
    outcomes: bool,
    duration: bool,
};

/// The duration is the lowest priority and drops whole first; the outcome
/// segment stays atomic and survives while the action keeps its protected
/// cells; only then does the action shorten with `…`.
fn fitFoldedSummary(primary: []const u8, outcomes: []const u8, duration: []const u8, cols: u16) FoldedFit {
    const primary_cells = display_width.visibleWidth(primary);
    const outcome_cells = display_width.visibleWidth(outcomes);
    const duration_cells = if (duration.len > 0) summary_gap.len + display_width.visibleWidth(duration) else 0;
    if (primary_cells + outcome_cells + duration_cells <= cols) {
        return .{ .primary = primary, .outcomes = outcomes.len > 0, .duration = duration.len > 0 };
    }
    if (primary_cells + outcome_cells <= cols) return .{ .primary = primary, .outcomes = outcomes.len > 0, .duration = false };
    const keep_outcomes = outcome_cells + @min(primary_cells, @import("../../core/output/activity_status.zig").protected_activity_cells) <= cols;
    const room = @as(usize, cols) - if (keep_outcomes) outcome_cells else 0;
    if (primary_cells <= room) return .{ .primary = primary, .outcomes = keep_outcomes, .duration = false };
    if (room == 0) return .{ .primary = "", .outcomes = keep_outcomes, .duration = false };
    return .{
        .primary = std.mem.trimEnd(u8, primary[0..line_break.fit(primary, room - 1).end], " \t\r\n"),
        .ellipsis = true,
        .outcomes = keep_outcomes,
        .duration = false,
    };
}

/// Writes a fitted summary. The action and duration take the row's
/// tertiary text style; the outcome segment takes the error role so a
/// problem lifts out of the row in color while its glyph and word carry it
/// everywhere else.
fn writeFoldedSummary(
    writer: *std.Io.Writer,
    fit: FoldedFit,
    outcomes: []const u8,
    duration: []const u8,
    style: SummaryStyle,
) !void {
    try writer.writeAll(style.marker_style);
    try writer.writeAll(tool_row_marker);
    try writer.writeAll(style.reset_style);
    try writer.writeByte(' ');
    try writer.writeAll(style.text_style);
    try writer.writeAll(fit.primary);
    if (fit.ellipsis) try writer.writeAll("…");
    if (fit.outcomes) {
        const outcome_style = if (style.text_style.len > 0) shared_theme.roleStyle(.err) else "";
        try writer.writeAll(style.reset_style);
        try writer.writeAll(outcome_style);
        try writer.writeAll(outcomes);
        try writer.writeAll(style.reset_style);
        try writer.writeAll(style.text_style);
    }
    if (fit.duration) {
        try writer.writeAll(summary_gap);
        try writer.writeAll(duration);
    }
    try writer.writeAll(style.reset_style);
}

/// One folded row for a tool batch: counts by kind, then failures, then the
/// settled calls' wall time, e.g.
/// `▸ Read 4 files, searched 2 times  ✗ 1 failed  1.2s`. Calls still running
/// are left to the status band; null while none has settled.
fn formatFoldedSummary(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    cols: u16,
    style: SummaryStyle,
) !?[]u8 {
    var counts = std.enums.EnumArray(FoldCategory, usize).initFill(0);
    var summary: Summary = .{};
    var first_start: ?i64 = null;
    var last_end: i64 = 0;
    var timed = true;
    for (status_indices) |status_index| {
        const entry_id = toolStatusEntryId(entries[status_index]).?;
        const detail = detailForEntry(details, detail_indices, entry_id);
        if (entryRunning(entries[status_index], detail)) continue;
        counts.getPtr(foldCategory(detail)).* += 1;
        observeTool(&summary, detail);
        if (codeCallDuration(detail)) |_| {
            const record = detail.?;
            first_start = if (first_start) |start| @min(start, record.created_at_ms) else record.created_at_ms;
            last_end = @max(last_end, record.settled_at_ms);
        } else timed = false;
    }
    if (summary.total == 0) return null;

    var phrase: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&phrase);
    var first = true;
    inline for (.{
        .{ FoldCategory.read, .fold_read_one, .fold_read_many },
        .{ FoldCategory.search, .fold_search_one, .fold_search_many },
        .{ FoldCategory.edit, .fold_edit_one, .fold_edit_many },
        .{ FoldCategory.run, .fold_run_one, .fold_run_many },
        .{ FoldCategory.desktop, .fold_desktop_one, .fold_desktop_many },
        .{ FoldCategory.web, .fold_web_one, .fold_web_many },
        .{ FoldCategory.visual, .fold_visual_one, .fold_visual_many },
        .{ FoldCategory.subagent, .fold_subagent_one, .fold_subagent_many },
        .{ FoldCategory.other, .fold_other_one, .fold_other_many },
    }) |item| {
        const count = counts.get(item[0]);
        if (count > 0) {
            if (!first) try phrase.writer.writeAll(i18n.ui_transcript.text(style.locale, .fold_separator));
            first = false;
            if (count == 1) {
                // A single desktop batch reads as its action ("controlled desktop").
                if (comptime item[0] == .desktop)
                    try phrase.writer.writeAll(i18n.ui_transcript.text(style.locale, item[1]))
                else
                    try i18n.ui_transcript.format(&phrase.writer, style.locale, item[1], .{count});
            } else try i18n.ui_transcript.format(&phrase.writer, style.locale, item[2], .{count});
        }
    }
    // Sentence case for scripts that have it.
    const written = phrase.written();
    if (written.len > 0) written[0] = std.ascii.toUpper(written[0]);
    var duration_buf: [24]u8 = undefined;
    var duration: []const u8 = "";
    if (timed) if (first_start) |start| {
        const ms: u64 = @intCast(@max(last_end - start, 0));
        if (ms >= min_fold_duration_ms) duration = formatFoldDuration(&duration_buf, ms);
    };
    // Six fixed localized outcome labels plus their usize counts are bounded.
    var outcome_buf: [1024]u8 = undefined;
    var outcomes: std.Io.Writer = .fixed(&outcome_buf);
    try appendOutcomes(&outcomes, summary, style.locale);

    // The marker and its space take two cells; below three cells the row is
    // the marker clipped to the width.
    if (cols < 3) return try clipSummary(alloc, tool_row_marker, cols);
    const fit = fitFoldedSummary(phrase.written(), outcomes.buffered(), duration, cols - 2);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writeFoldedSummary(&out.writer, fit, outcomes.buffered(), duration, style);
    return try out.toOwnedSlice();
}

const GroupBlock = struct { bytes: []u8, lines: []const transcript_blocks.LineProvenance };

/// Running calls show in the status band; the batch folds to one row
/// once one of them settles. Cancellation notices still follow it.
fn formatGroupBlock(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    focused_entry_id: ?u32,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !?GroupBlock {
    if (status_indices.len == 0) return null;
    var lines: std.ArrayList(transcript_blocks.LineProvenance) = .empty;
    errdefer lines.deinit(alloc);
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    if (try formatFoldedSummary(scratch, entries, status_indices, details, detail_indices, cols, style)) |row| {
        try out.writer.writeAll(row);
        try lines.append(alloc, .{ .entry = .{ .entry_id = entries[status_indices[0]].id(), .entry_class = .tool_status, .projection_part = .group_header } });
    }

    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry).?;
        const detail = detailForEntry(details, detail_indices, entry_id) orelse continue;
        if (detail.outcome != .cancelled) continue;
        // A child the user cancelled already shows its `⊘` state and reason on
        // its subagent row; only a turn cancellation adds the follow-up block.
        var loaded_result = try detail.loadResult(scratch);
        defer if (loaded_result) |*loaded| loaded.deinit(scratch);
        if (!status_keeps_own_row(entry, detail) and focused_entry_id != entry_id and
            tool_presentation.isSubagentUserCancelled(if (loaded_result) |loaded| loaded.bytes else "") and
            try SubagentRow.parse(scratch, entry, detail) != null) continue;

        const terminal = try transcript_blocks.renderEntryToBlock(scratch, entry, cols, styles);
        if (terminal.bytes.len > 0) {
            if (lines.items.len > 0) {
                try lines.append(alloc, .block_separator);
                try out.writer.writeAll("\n\n");
            }
            const count = std.mem.count(u8, std.mem.trimEnd(u8, terminal.bytes, "\n"), "\n") + 1;
            try lines.appendNTimes(alloc, .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_cancel } }, count);
            try out.writer.writeAll(terminal.bytes);
        }
        terminal.deinit(scratch);
    }
    if (lines.items.len == 0) {
        lines.deinit(alloc);
        mem_utils.deinitWriter(&out);
        return null;
    }
    const bytes = try out.toOwnedSlice();
    errdefer mem_utils.free(alloc, bytes);
    return .{ .bytes = bytes, .lines = try lines.toOwnedSlice(alloc) };
}

/// Generic lifecycle fallback rows carry no call target; the compact code row
/// keeps the tool name and reports the disposition as its reason instead.
fn isGenericFallbackPhrase(phrase: []const u8) bool {
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        inline for (.{ .not_executed, .unreported, .tool_cancelled, .tool_failed, .preserved }) |key| {
            const text = i18n.ui_transcript.text(locale, key);
            const prefix = "● ";
            const generic = if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text;
            if (std.mem.eql(u8, phrase, generic)) return true;
        }
    }
    return false;
}

fn codeCardOutcome(record: ?*const ToolDetailRecord) ?types.ToolOutcomeKind {
    const card = record orelse return null;
    if (card.fallback_disposition != null) return .failed;
    return card.outcome;
}

/// Subagent rows keep their typed identity phrase from stored arguments, since
/// the agent name lives in the action label. Other rows present the existing
/// status phrase with its action label separated the way styled status rows
/// are, so multi-word labels ("Timed out") never leak into the call target.
fn codeCallPhrase(scratch: std.mem.Allocator, locale: i18n.Locale, entry: TranscriptEntry, record: ?*const ToolDetailRecord) ![]const u8 {
    if (record) |value| {
        if (try value.loadArguments(scratch)) |loaded_args_val| {
            var loaded_args = loaded_args_val;
            defer loaded_args.deinit(scratch);
            const call: types.ToolCall = .{ .id = "", .name = value.tool_name, .arguments_json = loaded_args.bytes };
            if (try code_action_presentation.subagentIdentityPhrase(scratch, locale, call)) |phrase| return phrase;
        }
    }
    const raw_phrase = switch (entry) {
        .raw_bytes => |raw| try plainStatusPhrase(scratch, raw.bytes),
        else => null,
    } orelse return "";
    if (isGenericFallbackPhrase(raw_phrase)) return "";
    const phrase = try reprojectTruncatedCommandPhrase(scratch, raw_phrase, record) orelse raw_phrase;
    const split = if (record) |value|
        if (value.activity_kind == .command) commandLabelEnd(phrase, value) else knownLabelPrefix(phrase)
    else
        knownLabelPrefix(phrase);
    const label_end = split orelse return phrase;
    return std.fmt.allocPrint(scratch, "{s}\x1b[0m {s}", .{ phrase[0..label_end], phrase[label_end + 1 ..] });
}

fn codeCallDuration(record: ?*const ToolDetailRecord) ?u64 {
    const value = record orelse return null;
    if (value.origin != .live or value.created_at_ms <= 0 or value.settled_at_ms < value.created_at_ms) return null;
    return @intCast(value.settled_at_ms - value.created_at_ms);
}

/// Short tool name and display target of one code call row, as its tree row
/// shows them. Slices borrow `scratch` and the entry.
pub fn codeCallLabel(
    scratch: std.mem.Allocator,
    locale: i18n.Locale,
    entry: TranscriptEntry,
    record: *const ToolDetailRecord,
) !struct { tool: []const u8, target: []const u8 } {
    const call: code_action_presentation.Call = .{
        .tool_name = record.tool_name,
        .phrase = try codeCallPhrase(scratch, locale, entry, record),
        .state = .running,
    };
    return .{
        .tool = code_action_presentation.shortName(locale, record.tool_name),
        .target = code_action_presentation.callTarget(call),
    };
}

/// One bounded compact summary row per code action, owned by the card.
fn formatCodeBlock(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    card_index: usize,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    cols: u16,
    style: SummaryStyle,
) !GroupBlock {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const card_id = entries[card_index].id();
    const presentation_style: code_action_presentation.Style = if (style.reset_style.len == 0) .{ .locale = style.locale } else .{
        .locale = style.locale,
        .success = ui_render.system_notice_text_style,
        .failure = ui_render.red_style,
        .dim = ui_render.dim_style,
        .reset = style.reset_style,
    };

    var lines: std.ArrayList(transcript_blocks.LineProvenance) = .empty;
    errdefer lines.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    if (status_indices.len > 0) {
        const card = detailForEntry(details, detail_indices, card_id);
        const outcome = codeCardOutcome(card);
        const summary = if (status_indices.len == 1) try i18n.ui_transcript.allocFormat(scratch, style.locale, .call_one, .{status_indices.len}) else try i18n.ui_transcript.allocFormat(scratch, style.locale, .call_many, .{status_indices.len});
        const row = [_]code_action_presentation.Call{.{
            .tool_name = "",
            .phrase = summary,
            .state = if (outcome) |kind| switch (kind) {
                .completed => .completed,
                .deferred => .running,
                .failed, .denied, .cancelled => .failed,
            } else .running,
            .summary_row = true,
        }};
        try code_action_presentation.writeBlock(&out.writer, &row, cols, presentation_style);
        try lines.append(alloc, .{ .entry = .{ .entry_id = card_id, .entry_class = .tool_status, .projection_part = .group_header } });
    }
    const bytes = try out.toOwnedSlice();
    errdefer mem_utils.free(alloc, bytes);
    return .{ .bytes = bytes, .lines = try lines.toOwnedSlice(alloc) };
}

/// The minimum tail length accepted as an identity match in
/// reprojectTruncatedCommandPhrase. Genuinely truncated command phrases carry
/// roughly 116 bytes of command prefix (the compact activity bound), so a long
/// threshold cannot reject a real row; it exists to stop a short coincidental
/// tail from rewriting an unrelated one.
const min_reclip_tail_bytes = 16;

/// Returns the longest suffix of `text` that is also a prefix of `base`, when
/// it is long enough to prove the two share a command. O(n^2) over a frozen
/// phrase of at most ~120 bytes; the loop count is bounded and tiny.
fn commandTailMatch(text: []const u8, base: []const u8) ?[]const u8 {
    var len: usize = @min(text.len, base.len);
    while (len >= min_reclip_tail_bytes) : (len -= 1) {
        const tail = text[text.len - len ..];
        if (std.mem.startsWith(u8, base, tail)) return tail;
    }
    return null;
}

/// Substitutes the stored full command for a status phrase that was truncated
/// to the compact activity bound at generation time. Records carry the full
/// display whenever the command is known — captured runs, tty runs, and
/// terminal-session actions — so the phrase can be reclipped to the live
/// terminal width instead of keeping the frozen "..." marker.
///
/// The row's own leading label is preserved ("Running", "Ran", "Exited 1"):
/// the stored action label is a start-time prediction that cannot know the
/// settled outcome, and an active row must never be rewritten to the
/// completed label. Identity is proven by the command itself — the frozen
/// tail is a generation-time prefix of the stored display — which is a
/// stronger guard than comparing the predicted label against the row.
pub fn reprojectTruncatedCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
) !?[]const u8 {
    const record = detail orelse return null;
    if (!std.mem.endsWith(u8, phrase, "...")) return null;
    const command = record.command_display orelse return null;
    const body = phrase[0 .. phrase.len - "...".len];
    const tail = commandTailMatch(body, command) orelse return null;
    const label = body[0 .. body.len - tail.len];
    if (label.len == 0 or label[label.len - 1] != ' ') return null;
    return try std.fmt.allocPrint(scratch, "{s}{s}", .{ label, command });
}

/// Shell-highlight the command portion of a command phrase ("Running <cmd>",
/// "Ran <cmd>"). The leading action word and connector stay in the row's
/// ambient style; only the command's syntax tokens pick up palette colors.
/// `base_style` (the row's text style, when any) is re-established after every
/// token close so untokenized text keeps the row's color.
/// Multi-word status labels that can lead a command row when no label was
/// recorded. Mirrors the terminal-outcome labels composed in
/// tool_admission.permissionDeniedStatusLabel and the lifecycle rows.
fn knownLabelPrefix(phrase: []const u8) ?usize {
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        inline for (.{ .action_denied_auto, .action_review_incomplete, .action_permission_required, .action_safety_caution, .action_review_unavailable, .action_timed_out }) |key| {
            const label = i18n.ui_transcript.text(locale, key);
            if (std.mem.startsWith(u8, phrase, label) and phrase.len > label.len and phrase[label.len] == ' ')
                return label.len;
        }
    }
    return null;
}

/// Returns the byte index of the space that ends a command row's action label.
/// Prefer the recorded action label so multi-word labels ("Timed out") split
/// at the true boundary. Otherwise trust the stored command text:
/// prose-prefixed rows ("Reading project instructions before continuing:
/// <cmd>") end with it. Then known multi-word labels, then first space.
fn commandLabelEnd(phrase: []const u8, record: *const ToolDetailRecord) ?usize {
    const label_end = if (record.command_action_label) |action|
        if (std.mem.startsWith(u8, phrase, action) and phrase.len > action.len and phrase[action.len] == ' ')
            action.len
        else
            null
    else
        null;
    const display_end = if (record.command_display) |display| blk: {
        if (display.len == 0 or phrase.len <= display.len + 1) break :blk null;
        if (!std.mem.endsWith(u8, phrase, display)) break :blk null;
        const split_at = phrase.len - display.len - 1;
        break :blk if (phrase[split_at] == ' ') split_at else null;
    } else null;
    return label_end orelse display_end orelse knownLabelPrefix(phrase) orelse std.mem.indexOfScalar(u8, phrase, ' ');
}

fn highlightCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
) !?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const split = commandLabelEnd(phrase, record) orelse return null;
    const command = phrase[split + 1 ..];
    if (command.len == 0) return null;
    const theme = shared_theme.current();
    const profile = code_highlight_languages.resolve("sh").?;
    const variant: code_highlight.Theme = if (theme.light) .light else .dark;
    // Commands without tokens keep their exact plain bytes.
    const highlighted = try code_highlight.highlight(scratch, command, profile, variant, null);
    if (std.mem.eql(u8, highlighted, command)) return null;
    return try std.fmt.allocPrint(scratch, "{s} {s}", .{ phrase[0..split], highlighted });
}

fn formatExpandedChild(
    alloc: std.mem.Allocator,
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
    connector: []const u8,
    cols: u16,
    locale: i18n.Locale,
) ![]u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const indent = if (cols >= 6) "  " else "";
    const rail = if (std.mem.eql(u8, connector, "└")) "  " else "│ ";
    if (try SubagentRow.parse(scratch, entry, detail)) |row| {
        const head = try std.fmt.allocPrint(scratch, "{s}{s} {s}", .{ indent, connector, try row.format(scratch, cols, indent.len + 2) });
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer mem_utils.deinitWriter(&out);
        try out.writer.writeAll(try clipSummary(scratch, head, cols));
        var answer_lines = std.mem.splitScalar(u8, row.answer, '\n');
        while (answer_lines.next()) |line| {
            if (line.len == 0) continue;
            const indented = try std.fmt.allocPrint(scratch, "{s}{s}{s}", .{ indent, rail, line });
            try out.writer.print("\n{s}", .{try clipSummary(scratch, indented, cols)});
        }
        return out.toOwnedSlice();
    }
    const raw_phrase = switch (entry) {
        .raw_bytes => |raw| try plainStatusPhrase(scratch, raw.bytes),
        else => null,
    } orelse if (detail) |record| record.tool_name else i18n.ui_transcript.text(locale, .tool_activity);
    const phrase = try reprojectTruncatedCommandPhrase(
        scratch,
        raw_phrase,
        detail,
    ) orelse raw_phrase;
    // Expanded rows carry no ambient text style, so tokens highlight over the
    // terminal default foreground.
    const display_phrase = try highlightCommandPhrase(scratch, phrase, detail) orelse phrase;
    const child = try std.fmt.allocPrint(scratch, "{s}{s} {s}", .{ indent, connector, display_phrase });
    const clipped = try clipSummary(scratch, child, cols);
    const accented = if (entryShowsDiffStats(detail))
        try accentTrailingDiffStats(scratch, clipped)
    else
        clipped;
    const continuation = subagentStatusContinuation(entry, detail) orelse return mem_utils.dupe(alloc, accented);
    const continuation_row = try std.fmt.allocPrint(
        scratch,
        "{s}{s}{s}",
        .{ indent, rail, continuation },
    );
    return std.fmt.allocPrint(alloc, "{s}\n{s}", .{ accented, try clipSummary(scratch, continuation_row, cols) });
}

test "subagent rows fit columns at several widths and states" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    const detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent };
    const done_entry = TranscriptEntry{ .raw_bytes = .{
        .id = 1,
        .bytes = "● ✓ agent 1  Survey the auth module for token refresh  1 tool  0:08  gpt-5  1.2k tokens  $0.02\n  ⎿ Refresh lives in auth.txt\n    … +2 lines\n",
        .class = .tool_status,
    } };
    const row = (try SubagentRow.parse(scratch, done_entry, &detail)).?;
    try std.testing.expectEqualStrings("  ⎿ Refresh lives in auth.txt\n    … +2 lines", row.answer);
    const cases = [_]struct { cols: u16, expected: []const u8 }{
        .{ .cols = 110, .expected = "✓ agent 1  Survey the auth module for token refresh  1 tool  0:08  gpt-5  1.2k tokens  $0.02" },
        .{ .cols = 80, .expected = "✓ agent 1  Survey the auth module for…  1 tool  0:08  gpt-5  1.2k tokens  $0.02" },
        .{ .cols = 60, .expected = "✓ agent 1  Survey the aut…  1 tool  0:08  gpt-5  1.2k tokens" },
        .{ .cols = 40, .expected = "✓ agent 1  Survey the aut…  1 tool  0:08" },
    };
    for (cases) |case| {
        const text = try row.format(scratch, case.cols, 0);
        try std.testing.expectEqualStrings(case.expected, text);
        try std.testing.expect(display_width.visibleWidth(text) <= case.cols);
    }
    const running_entry = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● ⠧ reviewer  Check the config loader for duplicate keys  Reading config.zig  2 tools  1:05\n", .class = .tool_status } };
    const running = (try SubagentRow.parse(scratch, running_entry, &detail)).?;
    try std.testing.expectEqualStrings("⠧ reviewer  Check the co…  Reading config.zig  2 tools  1:05", try running.format(scratch, 60, 0));
    const failed_entry = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● ✗ reviewer  x  invalid arguments: unknown field \"name\"\n", .class = .tool_status } };
    const failed = (try SubagentRow.parse(scratch, failed_entry, &detail)).?;
    try std.testing.expectEqualStrings("✗ reviewer  x  invalid arguments: unknown field \"name\"", try failed.format(scratch, 60, 0));
}

fn installExpandedGroup(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    summary: Summary,
    cols: u16,
    style: SummaryStyle,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    const header = try formatGroupHeader(alloc, summary, cols, style);
    defer mem_utils.free(alloc, header);
    for (status_indices, 0..) |status_index, child_index| {
        try build_checkpoint.tick(checkpoint);
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry).?;
        const detail = detailForEntry(details, detail_indices, entry_id);
        const connector = if (child_index + 1 == status_indices.len) "└" else "├";
        const child = try formatExpandedChild(alloc, entry, detail, connector, cols, style.locale);
        const bytes = if (child_index == 0) blk: {
            defer mem_utils.free(alloc, child);
            break :blk try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ header, child });
        } else child;
        try projection.setOwnedOverride(alloc, status_index, .tool_status, bytes);
    }
}

fn presentationGroupId(
    detail: ?*const ToolDetailRecord,
) ?types.ToolPresentationGroupId {
    const record = detail orelse return null;
    return record.presentation_group_id;
}

fn statusIndexLessThan(
    entries: []const TranscriptEntry,
    lhs: usize,
    rhs: usize,
) bool {
    return toolStatusEntryId(entries[lhs]).? < toolStatusEntryId(entries[rhs]).?;
}

fn hideAttachedRows(
    entries: []const TranscriptEntry,
    entry_actions: []transcript_blocks.EntryRenderAction,
    status_index: usize,
) void {
    var index = status_index + 1;
    while (index < entries.len) : (index += 1) {
        if (toolStatusEntryId(entries[index]) != null) break;
        if (isAttachedEntry(entries[index])) {
            entry_actions[index] = .hide;
            continue;
        }
        if (!isTransparentCompactEntry(entries[index])) break;
    }
}

fn build(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
) !Projection {
    return buildWithStyle(alloc, entries, details, cols, null, .{}, .{}, .compact, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

fn buildStyled(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !Projection {
    return buildWithStyle(alloc, entries, details, cols, null, style, styles, .compact, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildExpandedStyledInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyle(alloc, entries, details, cols, null, style, styles, .expanded, checkpoint);
}

pub fn buildExpandedRelationshipsInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyle(
        alloc,
        entries,
        details,
        std.math.maxInt(u16),
        null,
        .{},
        .{},
        .expanded,
        checkpoint,
    );
}

pub fn materializeExpandedRelationshipsRangeInterruptible(
    alloc: std.mem.Allocator,
    relationships: *const Projection,
    start_index: usize,
    cols: u16,
    style: SummaryStyle,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    std.debug.assert(start_index <= relationships.entry_actions.items.len);
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    try projection.entry_actions.ensureTotalCapacity(
        alloc,
        relationships.entry_actions.items.len - start_index,
    );
    for (relationships.entry_actions.items[start_index..]) |action| {
        try build_checkpoint.tick(checkpoint);
        switch (action) {
            .keep => projection.entry_actions.appendAssumeCapacity(.keep),
            .hide => projection.entry_actions.appendAssumeCapacity(.hide),
            .override => |override| {
                const bytes = try materializeExpandedOverride(
                    alloc,
                    override.bytes,
                    cols,
                    style,
                );
                try projection.appendOwnedOverride(alloc, override.kind, bytes);
            },
        }
    }
    return projection;
}

fn materializeExpandedOverride(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    cols: u16,
    style: SummaryStyle,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const clipped = try clipSummary(alloc, line, cols);
        defer mem_utils.free(alloc, clipped);
        if (std.mem.startsWith(u8, line, tool_row_marker)) {
            const styled = try applySummaryStyle(alloc, clipped, style);
            defer mem_utils.free(alloc, styled);
            try out.writer.writeAll(styled);
        } else {
            try out.writer.writeAll(clipped);
        }
    }
    return out.toOwnedSlice();
}

pub fn buildStyledFocusedInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyle(
        alloc,
        entries,
        details,
        cols,
        focused_entry_id,
        style,
        styles,
        .compact,
        checkpoint,
    );
}

fn buildWithStyle(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    mode: ProjectionMode,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    try projection.entry_actions.appendNTimes(alloc, .keep, entries.len);
    if (mode == .compact) {
        for (entries, projection.entry_actions.items) |entry, *action| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .command_output) {
                    action.* = .hide;
                },
                else => {},
            }
        }
    }

    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer detail_indices.deinit(alloc);
    for (details, 0..) |detail, detail_index| {
        try build_checkpoint.tick(checkpoint);
        const result = try detail_indices.getOrPut(alloc, detail.entry_id);
        if (!result.found_existing) result.value_ptr.* = detail_index;
    }

    const presentation_group_indices = try alloc.alloc(?usize, entries.len);
    defer mem_utils.free(alloc, presentation_group_indices);
    @memset(presentation_group_indices, null);

    var presentation_groups: std.ArrayList(PresentationGroup) = .empty;
    defer {
        for (presentation_groups.items) |*group| group.deinit(alloc);
        presentation_groups.deinit(alloc);
    }
    var presentation_group_by_id: std.AutoHashMapUnmanaged(
        types.ToolPresentationGroupId,
        usize,
    ) = .empty;
    defer presentation_group_by_id.deinit(alloc);

    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        if (mode == .compact and !transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, &detail_indices, entry_id);
        const code_card = !isHostLifecycleStatus(entry) and joinsCompactCodeBlock(detail, mode);
        if (!code_card and status_keeps_own_row(entry, detail)) continue;
        const group_id = presentationGroupId(detail) orelse continue;

        const result = try presentation_group_by_id.getOrPut(alloc, group_id);
        if (!result.found_existing) {
            result.value_ptr.* = presentation_groups.items.len;
            try presentation_groups.append(alloc, .{ .anchor_index = entry_index });
        }
        const group_index = result.value_ptr.*;
        const group = &presentation_groups.items[group_index];
        if (code_card) {
            // The card anchors the block; a duplicate card hides with the children.
            if (group.code_card_index == null) {
                group.code_card_index = entry_index;
                group.anchor_index = entry_index;
            }
        } else {
            try group.status_indices.append(alloc, entry_index);
            observeTool(&group.summary, detail);
        }
        presentation_group_indices[entry_index] = group_index;
    }
    for (presentation_groups.items) |*group| {
        try build_checkpoint.tick(checkpoint);
        sort_utils.sort(
            usize,
            group.status_indices.items,
            entries,
            statusIndexLessThan,
        );
    }

    if (mode == .expanded) {
        for (presentation_groups.items) |*group| {
            try build_checkpoint.tick(checkpoint);
            try installExpandedGroup(
                alloc,
                &projection,
                entries,
                group.status_indices.items,
                details,
                &detail_indices,
                group.summary,
                cols,
                style,
                checkpoint,
            );
        }

        var expanded_index: usize = 0;
        while (expanded_index < entries.len) {
            try build_checkpoint.tick(checkpoint);
            if (presentation_group_indices[expanded_index] != null) {
                expanded_index += 1;
                continue;
            }
            const entry_id = toolStatusEntryId(entries[expanded_index]) orelse {
                expanded_index += 1;
                continue;
            };
            const detail = detailForEntry(details, &detail_indices, entry_id);
            if (status_keeps_own_row(entries[expanded_index], detail)) {
                expanded_index += 1;
                continue;
            }

            var status_indices: std.ArrayList(usize) = .empty;
            defer status_indices.deinit(alloc);
            var summary: Summary = .{};
            while (expanded_index < entries.len) : (expanded_index += 1) {
                try build_checkpoint.tick(checkpoint);
                if (presentation_group_indices[expanded_index] != null) break;
                if (toolStatusEntryId(entries[expanded_index])) |group_entry_id| {
                    const group_detail = detailForEntry(details, &detail_indices, group_entry_id);
                    if (status_keeps_own_row(entries[expanded_index], group_detail)) break;
                    observeTool(&summary, group_detail);
                    try status_indices.append(alloc, expanded_index);
                    continue;
                }
                if (!isAttachedEntry(entries[expanded_index]) and
                    !isTransparentCompactEntry(entries[expanded_index])) break;
            }
            try installExpandedGroup(
                alloc,
                &projection,
                entries,
                status_indices.items,
                details,
                &detail_indices,
                summary,
                cols,
                style,
                checkpoint,
            );
        }
        return projection;
    }

    var index: usize = 0;
    while (index < entries.len) {
        try build_checkpoint.tick(checkpoint);
        if (projection.entry_actions.items[index] != .keep) {
            index += 1;
            continue;
        }
        const entry_id = toolStatusEntryId(entries[index]) orelse {
            index += 1;
            continue;
        };
        // A status hidden from compact presentation (Ctrl+L hides every
        // retained entry) cannot open a run: the run would own no visible row.
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entries[index])) {
            index += 1;
            continue;
        }

        if (presentation_group_indices[index]) |group_index| {
            const group = &presentation_groups.items[group_index];
            if (index != group.anchor_index) {
                projection.entry_actions.items[index] = .hide;
                index += 1;
                continue;
            }
            for (group.status_indices.items) |status_index| {
                projection.entry_actions.items[status_index] = .hide;
                hideAttachedRows(
                    entries,
                    projection.entry_actions.items,
                    status_index,
                );
            }

            const block = if (group.code_card_index) |card_index|
                try formatCodeBlock(
                    alloc,
                    entries,
                    card_index,
                    group.status_indices.items,
                    details,
                    &detail_indices,
                    cols,
                    style,
                )
            else
                try formatGroupBlock(
                    alloc,
                    entries,
                    group.status_indices.items,
                    details,
                    &detail_indices,
                    focused_entry_id,
                    cols,
                    style,
                    styles,
                );
            if (block) |bytes| {
                try projection.setOwnedGroup(alloc, index, bytes);
            } else {
                projection.entry_actions.items[index] = .hide;
            }
            index += 1;
            continue;
        }

        const detail = detailForEntry(details, &detail_indices, entry_id);
        if (status_keeps_own_row(entries[index], detail)) {
            index += 1;
            continue;
        }

        const first_index = index;
        var status_indices: std.ArrayList(usize) = .empty;
        defer status_indices.deinit(alloc);

        while (index < entries.len) : (index += 1) {
            try build_checkpoint.tick(checkpoint);
            if (!transcript_blocks.isEntryVisibleInCompactPresentation(entries[index])) continue;
            if (presentation_group_indices[index] != null) break;
            if (toolStatusEntryId(entries[index])) |group_entry_id| {
                const group_detail = detailForEntry(details, &detail_indices, group_entry_id);
                if (status_keeps_own_row(entries[index], group_detail)) break;
                try status_indices.append(alloc, index);
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (isAttachedEntry(entries[index])) {
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (!isTransparentCompactEntry(entries[index])) break;
        }

        const block = try formatGroupBlock(
            alloc,
            entries,
            status_indices.items,
            details,
            &detail_indices,
            focused_entry_id,
            cols,
            style,
            styles,
        );
        if (block) |bytes| try projection.setOwnedGroup(alloc, first_index, bytes);
    }

    return projection;
}

test "tool relationship grouping retries cleanly after cancellation" {
    const alloc = std.testing.allocator;
    const entries = try alloc.alloc(TranscriptEntry, 5_000);
    defer alloc.free(entries);
    for (entries, 0..) |*entry, index| {
        entry.* = .{ .raw_bytes = .{
            .id = @intCast(index + 1),
            .bytes = @constCast("retained\n"),
        } };
    }
    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);

    try std.testing.expectError(
        error.InputPending,
        buildExpandedRelationshipsInterruptible(alloc, entries, &.{}, &checkpoint),
    );
    var retry = try buildExpandedRelationshipsInterruptible(alloc, entries, &.{}, null);
    defer retry.deinit(alloc);
    try std.testing.expectEqual(entries.len, retry.entry_actions.items.len);
    try std.testing.expect(retry.entry_actions.items[0] == .keep);
    try std.testing.expect(retry.entry_actions.items[entries.len - 1] == .keep);
}

test "clipSummary clips styled text by visible width and closes open SGR" {
    const alloc = std.testing.allocator;

    const before_style = try clipSummary(alloc, "├ Wrote a/very/long/path/that/overflows.zig \x1b[32m+143\x1b[0m", 20);
    defer alloc.free(before_style);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(before_style) <= 20);
    try std.testing.expect(std.mem.find(u8, before_style, "\x1b") == null);

    const inside_style = try clipSummary(alloc, "├ Wrote x \x1b[32m+143\x1b[0m", 13);
    defer alloc.free(inside_style);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(inside_style) <= 13);
    try std.testing.expect(std.mem.endsWith(u8, inside_style, "\x1b[0m"));
}

fn expectPlainProjection(expected: []const u8, rendered: []const u8) !void {
    const alloc = std.testing.allocator;
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(alloc);
    var index: usize = 0;
    while (index < rendered.len) {
        if (skipSgrSequence(rendered, &index)) continue;
        try plain.append(alloc, rendered[index]);
        index += 1;
    }
    try std.testing.expectEqualStrings(expected, plain.items);
}

test "expanded completed command rows reproject captured and legacy arguments" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ ("alpha-beta-gamma-delta-" ** 8);
    const arguments_json = try std.fmt.allocPrint(
        alloc,
        "{{\"command\":{f}}}",
        .{std.json.fmt(command, .{})},
    );
    defer alloc.free(arguments_json);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mprintf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = arguments_json,
            .command_display = @constCast(command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
    };

    var narrow = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, .{}, .{}, null);
    defer narrow.deinit(alloc);
    const narrow_row = narrow.entry_actions.items[0].override.bytes;
    // The row carries styling (the command verb token), so the clip closes it.
    try std.testing.expect(std.mem.endsWith(u8, narrow_row, "…\x1b[0m"));
    try std.testing.expect(std.mem.find(u8, narrow_row, "alpha-beta-gamma") != null);

    var wide = try buildExpandedStyledInterruptible(alloc, &entries, &details, 240, .{}, .{}, null);
    defer wide.deinit(alloc);
    try expectPlainProjection(
        "▸ 1 tool call  1 command\n  └ Ran printf " ++ ("alpha-beta-gamma-delta-" ** 8),
        wide.entry_actions.items[0].override.bytes,
    );

    const legacy_details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .outcome = .completed,
        },
    };
    var legacy = try buildExpandedStyledInterruptible(alloc, &entries, &legacy_details, 240, .{}, .{}, null);
    defer legacy.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, legacy.entry_actions.items[0].override.bytes, "..."));

    const relative_command = "cd ./packages/cli && " ++ ("printf relative-path " ** 6);
    const relative_arguments_json = try std.fmt.allocPrint(
        alloc,
        "{{\"command\":{f}}}",
        .{std.json.fmt(relative_command, .{})},
    );
    defer alloc.free(relative_arguments_json);
    const relative_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran cd ./packages/cli && printf relative-path printf relative-path printf relative-path printf relative-path printf relative-path pri...\n",
            .class = .tool_status,
        } },
    };
    const relative_details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = relative_arguments_json,
            .command_display = @constCast(relative_command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
    };
    var relative = try buildExpandedStyledInterruptible(alloc, &relative_entries, &relative_details, 240, .{}, .{}, null);
    defer relative.deinit(alloc);
    try expectPlainProjection(
        "▸ 1 tool call  1 command\n  └ Ran cd ./packages/cli && printf" ++ (" relative-path printf" ** 5) ++ " relative-path ",
        relative.entry_actions.items[0].override.bytes,
    );

    const compatibility_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Installed skill printf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\n",
            .class = .tool_status,
        } },
    };
    const compatibility_details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .captured_command = true,
        .activity_kind = .command,
        .arguments_json = arguments_json,
        .command_display = @constCast(command),
        .command_action_label = @constCast("Installed skill"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};
    var compatibility = try buildExpandedStyledInterruptible(alloc, &compatibility_entries, &compatibility_details, 240, .{}, .{}, null);
    defer compatibility.deinit(alloc);
    try expectPlainProjection(
        "▸ 1 tool call  1 command\n  └ Installed skill printf " ++ ("alpha-beta-gamma-delta-" ** 8),
        compatibility.entry_actions.items[0].override.bytes,
    );
}

test "expanded group children reproject stored commands at the current width" {
    const alloc = std.testing.allocator;
    const command = "bun run " ++ ("pipeline-stage-" ** 10);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mbun run pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeli...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .captured_command = false,
        .activity_kind = .command,
        .command_display = @constCast(command),
        .command_action_label = @constCast("Ran"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};

    var wide = try buildExpandedStyledInterruptible(alloc, &entries, &details, 400, .{}, .{}, null);
    defer wide.deinit(alloc);
    try expectPlainProjection(
        "▸ 1 tool call  1 command\n  └ Ran bun run " ++ ("pipeline-stage-" ** 10),
        wide.entry_actions.items[0].override.bytes,
    );

    var narrow = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, .{}, .{}, null);
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, narrow.entry_actions.items[0].override.bytes, "…\x1b[0m"));
    try std.testing.expect(std.mem.find(u8, narrow.entry_actions.items[0].override.bytes, "...") == null);
}

test "command reprojection rejects a record carrying a different command" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mprintf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .activity_kind = .command,
        .command_display = @constCast("zig build test --release"),
        .command_action_label = @constCast("Ran"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 240, .{}, .{}, null);
    defer projection.deinit(alloc);
    // The frozen tail is no prefix of the stored command, so the row is left
    // untouched rather than rewritten with unrelated content.
    try std.testing.expect(std.mem.endsWith(u8, projection.entry_actions.items[0].override.bytes, "..."));
    try std.testing.expect(std.mem.find(u8, projection.entry_actions.items[0].override.bytes, "zig build") == null);
}

test "command reprojection keeps the row's own label across lifecycle states" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ ("alpha-beta-gamma-delta-" ** 8);
    const frozen_tail = "printf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-";

    const Case = struct {
        label: []const u8,
        outcome: ?types.ToolOutcomeKind,
        stored_action: []const u8,
    };
    const cases = [_]Case{
        // Active row: outcome not yet set, stored label is the start-time
        // prediction. The live row must keep "Running", never flip to "Ran".
        .{ .label = "Running", .outcome = null, .stored_action = "Ran" },
        // Plain success: the historical happy path.
        .{ .label = "Ran", .outcome = .completed, .stored_action = "Ran" },
        // Nonzero exit: the tool completed but the settled label carries the
        // exit code the start-time prediction could not know.
        .{ .label = "Exited 1", .outcome = .completed, .stored_action = "Ran" },
        // Failed tool outcome with a divergent settled label.
        .{ .label = "Failed", .outcome = .failed, .stored_action = "Observed" },
    };

    for (cases, 0..) |case, index| {
        const bytes = try std.fmt.allocPrint(
            alloc,
            "● {s}\x1b[0m \x1b[38;5;245m{s}...\x1b[0m\n",
            .{ case.label, frozen_tail },
        );
        defer alloc.free(bytes);
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = bytes, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{.{
            .entry_id = @intCast(index + 1),
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .command_display = @constCast(command),
            .command_action_label = @constCast(case.stored_action),
            .outcome = case.outcome,
        }};

        var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 240, .{}, .{}, null);
        defer projection.deinit(alloc);
        const row = projection.entry_actions.items[0].override.bytes;

        // The frozen marker is gone, the full command is present, and the
        // row keeps its own label rather than the stored prediction.
        try std.testing.expect(std.mem.find(u8, row, "...") == null);
        try std.testing.expect(std.mem.find(u8, row, "alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta") != null);
        const expected_prefix = try std.fmt.allocPrint(alloc, "\n  └ {s} ", .{case.label});
        defer alloc.free(expected_prefix);
        try std.testing.expect(std.mem.find(u8, row, expected_prefix) != null);
    }
}

test "command tail match requires an identity-length prefix" {
    try std.testing.expect(commandTailMatch("Ran zig build test --release", "zig build test --release --verbose") != null);
    try std.testing.expect(commandTailMatch("Ran head -6; echo done", "git status") == null);
    try std.testing.expect(commandTailMatch("Ran x", "x") == null);
    try std.testing.expect(commandTailMatch("", "anything") == null);
}

test "folded tool group clips its summary separately from cancellation feedback" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "■ Cancelled sleep waiting command words extend past line two",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
    };

    var projection = try build(alloc, &entries, &details, 24);
    defer projection.deinit(alloc);

    const bytes = projection.entry_actions.items[0].override.bytes;
    const gap = std.mem.find(u8, bytes, "\n\n") orelse return error.TestExpectedEqual;
    var group_lines = std.mem.splitScalar(u8, bytes[0..gap], '\n');
    var group_line_count: usize = 0;
    while (group_lines.next()) |line| {
        group_line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 1), group_line_count);

    var feedback_lines = std.mem.splitScalar(u8, bytes[gap + 2 ..], '\n');
    while (feedback_lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
}

test "full projection keeps sibling tools in creation order across assistant prose" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Running second", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Running first", .class = .tool_status } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "provider bridge");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
        .{
            .entry_id = 3,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, .{}, .{}, null);
    defer projection.deinit(alloc);

    try expectPlainProjection(
        "▸ 2 tool calls  2 commands\n  ├ Running first",
        projection.entry_actions.items[2].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try expectPlainProjection("  └ Running second", projection.entry_actions.items[0].override.bytes);
}

test "compact replayed code action counts its calls in one width-safe summary row" {
    const alloc = std.testing.allocator;
    const code_group = types.ToolPresentationGroupId{ .turn_id = 2, .anchor_step_id = 1 };
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "✓ python  1.2s\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read README.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Timed out sleep 30 && printf done\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .origin = .recorded, .tool_name = @constCast("code_action"), .outcome = .completed, .presentation_group_id = code_group },
        .{ .entry_id = 2, .origin = .recorded, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed, .presentation_group_id = code_group },
        .{ .entry_id = 3, .origin = .recorded, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .failed, .command_process_presentation = .timed_out, .presentation_group_id = code_group },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "  └ ✓   2 tool calls",
        projection.entry_actions.items[0].override.bytes,
    );

    var narrow = try build(alloc, &entries, &details, 24);
    defer narrow.deinit(alloc);
    var lines = std.mem.splitScalar(u8, narrow.entry_actions.items[0].override.bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "folded command summary treats absent exit evidence and exit zero as success" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran printf done\n", .class = .tool_status } },
    };
    for ([_]?types.CommandProcessPresentation{ null, .{ .exit_code = 0 } }) |presentation| {
        const details = [_]ToolDetailRecord{.{ .entry_id = 1, .origin = .recorded, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed, .command_process_presentation = presentation }};
        var projection = try build(alloc, &entries, &details, 120);
        defer projection.deinit(alloc);
        try std.testing.expectEqualStrings("▸ Ran 1 command", projection.entry_actions.items[0].override.bytes);
    }
}

fn checkPresentationGroupingAllocationFailures(alloc: std.mem.Allocator) !void {
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran second", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 3, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran first", .class = .tool_status } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "provider bridge");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .outcome = .completed,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .outcome = .completed,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };

    var projection = build(alloc, &entries, &details, 120) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("▸ Ran 2 commands", projection.entry_actions.items[0].override.bytes);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
}

test "presentation grouping is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkPresentationGroupingAllocationFailures,
        .{},
    );
}

test "visual epoch reset leaves hidden ungrouped tool rows without a group block" {
    // Ctrl+L hides every retained entry inline; a hidden status at the head of
    // an ungrouped run used to start a group with no visible rows and index
    // its first status.
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .inline_hidden = true, .bytes = "● Ran ls\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .inline_hidden = true, .bytes = "│ out\n", .class = .command_output } },
        .{ .raw_bytes = .{ .id = 3, .inline_hidden = true, .bytes = "● Edited notes.txt +1 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "welcome\n", .class = .welcome } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    for (projection.entry_actions.items) |action| try std.testing.expect(action != .override);
}

test "styled compact row preserves the clipped width" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
    };

    var projection = try buildStyled(alloc, &entries, &details, 2, .{
        .marker_style = "\x1b[38;5;81m",
        .text_style = "\x1b[1;3m",
        .reset_style = "\x1b[0m",
    }, .{});
    defer projection.deinit(alloc);
    const summary = projection.entry_actions.items[0].override.bytes;

    var lines = std.mem.splitScalar(u8, summary, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 2);
    }
    try std.testing.expectEqual(@as(usize, 1), line_count);
}

test "expanded tool relationships materialize at multiple widths" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "Listed .", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("glob_files"), .activity_kind = .list },
    };
    const style = SummaryStyle{
        .marker_style = "\x1b[38;5;81m",
        .text_style = "\x1b[1;3m",
        .reset_style = "\x1b[0m",
    };

    var relationships = try buildExpandedRelationshipsInterruptible(
        alloc,
        &entries,
        &details,
        null,
    );
    defer relationships.deinit(alloc);
    var narrow = try materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        2,
        style,
        null,
    );
    defer narrow.deinit(alloc);
    var wide = try materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        80,
        style,
        null,
    );
    defer wide.deinit(alloc);

    var narrow_lines = std.mem.splitScalar(u8, narrow.entry_actions.items[0].override.bytes, '\n');
    while (narrow_lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 2);
    }
    try std.testing.expectEqualStrings(
        "\x1b[38;5;81m▸\x1b[0m \x1b[1;3m1 tool call  1 list\x1b[0m\n  └ Listed .",
        wide.entry_actions.items[0].override.bytes,
    );
}

fn fittedSummaryText(scratch: std.mem.Allocator, primary: []const u8, outcomes: []const u8, duration: []const u8, cols: u16) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    try writeFoldedSummary(&out.writer, fitFoldedSummary(primary, outcomes, duration, cols - 2), outcomes, duration, .{});
    return out.written();
}

test "metadata folded summary drops elapsed whole, then clips its action, in a stable field order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const primary = "读取 2 个文件，搜索 1 次，修改 2 个文件，运行 2 条命令";
    const full_width: u16 = @intCast(2 + display_width.visibleWidth(primary) + summary_gap.len + 3);
    for ([_]u16{ full_width, full_width - 1, 60, 40, 20 }) |cols| {
        const fitted = try fittedSummaryText(scratch, primary, "", "11s", cols);
        try std.testing.expect(display_width.visibleWidth(fitted) <= cols);
        if (cols == full_width) {
            try std.testing.expect(std.mem.endsWith(u8, fitted, "  11s"));
        } else {
            try std.testing.expect(std.mem.find(u8, fitted, "11s") == null);
            try std.testing.expect(!std.mem.endsWith(u8, fitted, "1…"));
        }
    }

    // Outcomes precede the duration at every width, and outlast it.
    const outcome_primary = "Read 2 files, ran 2 commands";
    const outcomes = "  ✗ 1 failed";
    const roomy = try fittedSummaryText(scratch, outcome_primary, outcomes, "11s", 80);
    try std.testing.expectEqualStrings("▸ Read 2 files, ran 2 commands  ✗ 1 failed  11s", roomy);
    const tight = try fittedSummaryText(scratch, outcome_primary, outcomes, "11s", 44);
    try std.testing.expectEqualStrings("▸ Read 2 files, ran 2 commands  ✗ 1 failed", tight);
    const clipped = try fittedSummaryText(scratch, outcome_primary, outcomes, "11s", 40);
    try std.testing.expect(std.mem.endsWith(u8, clipped, "…  ✗ 1 failed"));
    try std.testing.expect(display_width.visibleWidth(clipped) <= 40);
    const narrow = try fittedSummaryText(scratch, outcome_primary, outcomes, "11s", 20);
    try std.testing.expect(std.mem.find(u8, narrow, "failed") == null);
    try std.testing.expect(std.mem.endsWith(u8, narrow, "…"));
}

test "folded summary marks failures with a glyph and word and omits sub-second wall time" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran true\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran false\n", .class = .tool_status } },
    };
    const ok = [_]ToolDetailRecord{
        .{ .entry_id = 1, .origin = .live, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed, .created_at_ms = 1_000, .settled_at_ms = 1_100 },
        .{ .entry_id = 2, .origin = .live, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed, .created_at_ms = 1_000, .settled_at_ms = 1_200 },
    };
    var clean = try build(alloc, &entries, &ok, 80);
    defer clean.deinit(alloc);
    try std.testing.expectEqualStrings("▸ Ran 2 commands", clean.entry_actions.items[0].override.bytes);

    const failed = [_]ToolDetailRecord{
        ok[0],
        .{ .entry_id = 2, .origin = .live, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed, .command_process_presentation = .{ .exit_code = 2 }, .created_at_ms = 1_000, .settled_at_ms = 2_700 },
    };
    var marked = try build(alloc, &entries, &failed, 80);
    defer marked.deinit(alloc);
    try std.testing.expectEqualStrings("▸ Ran 2 commands  ✗ 1 failed  1.7s", marked.entry_actions.items[0].override.bytes);

    const denied = [_]ToolDetailRecord{
        ok[0],
        .{ .entry_id = 2, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .denied },
    };
    var refused = try build(alloc, &entries, &denied, 80);
    defer refused.deinit(alloc);
    try std.testing.expectEqualStrings("▸ Ran 2 commands  ⊘ 1 denied", refused.entry_actions.items[0].override.bytes);
}

test "visual tool classifies as visual rather than web or open in both folded and expanded views" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Failed hello-visual\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .origin = .live, .tool_name = @constCast("visual"), .activity_kind = .visual, .outcome = .failed },
    };

    var folded_zh = try buildWithStyle(alloc, &entries, &details, 80, null, .{ .locale = .zh }, .{}, .compact, null);
    defer folded_zh.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, folded_zh.entry_actions.items[0].override.bytes, "绘制 1 个视图") != null);
    try std.testing.expect(std.mem.find(u8, folded_zh.entry_actions.items[0].override.bytes, "访问网络") == null);

    var expanded_zh = try buildWithStyle(alloc, &entries, &details, 80, null, .{ .locale = .zh }, .{}, .expanded, null);
    defer expanded_zh.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, expanded_zh.entry_actions.items[0].override.bytes, "1 可视化") != null);
    try std.testing.expect(std.mem.find(u8, expanded_zh.entry_actions.items[0].override.bytes, "1 打开") == null);
}
