//! Host-built turn evidence card: what one completed root turn's tool trace
//! shows for its done condition, commands, changed files, and decisions.
//! Rows carry meaning with a glyph and a localized word (✓ evidenced,
//! ✗ failed, ! no evidence), so the card reads the same without color. No
//! boxes or rules; every row fits the width with a trailing ellipsis.
//!
//! The transcript stores the card as one full-only notice whose body is a
//! locale-independent concatenation of catalog labels and terminal-safe
//! encoded agent text, one row per line. Ctrl+O paint renders it in the
//! transcript locale, then fits and colors it at the current width. The card
//! is regenerated from execution memory on resume and is never persisted
//! separately or shown to the model.
const std = @import("std");
const i18n = @import("../../core/i18n/i18n.zig");
const display_width = @import("../../core/shared/display_width.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const localized_text = @import("../../core/i18n/localized_text.zig");
const turn_evidence = @import("../../core/agent/turn_evidence.zig");
const ui_render = @import("../render.zig");

const messages = i18n.ui_transcript;
const LocalizedText = localized_text.LocalizedText;

/// Canonical topic identifying a card notice at paint time.
const topic = "evidence card";

/// Newest command rows kept; older runs fold into one omission row.
const max_command_rows = 8;

const status_indent = "  ";
const detail_indent = "    ";

pub fn is_card_notice(notice_topic: []const u8) bool {
    return std.mem.eql(u8, notice_topic, topic);
}

/// SGR per row role. All fields empty (the default) writes no escapes.
pub const Palette = struct {
    label: []const u8 = "",
    ok: []const u8 = "",
    fail: []const u8 = "",
    warn: []const u8 = "",
    dim: []const u8 = "",
    reset: []const u8 = "",

    fn get(self: Palette, role: Role) []const u8 {
        return switch (role) {
            .none => "",
            .label => self.label,
            .ok => self.ok,
            .fail => self.fail,
            .warn => self.warn,
            .dim => self.dim,
        };
    }
};

/// `width` null leaves rows unclipped. `color` true uses the active theme;
/// callers pass false for NO_COLOR, TERM=dumb, or a non-terminal stream.
pub const Style = struct {
    width: ?usize = null,
    color: bool = false,
};

/// Writes the card rows, each ending in a newline, or nothing for an empty
/// card. Shared by every non-transcript surface (ask stderr).
pub fn write_plain(
    writer: *std.Io.Writer,
    locale: i18n.Locale,
    card: *const turn_evidence.Card,
    style: Style,
) std.Io.Writer.Error!void {
    const palette: Palette = if (style.color) .{
        .label = ui_render.system_notice_label_style,
        .ok = ui_render.green_style,
        .fail = ui_render.red_style,
        .warn = ui_render.warning_style,
        .dim = ui_render.dim_style,
        .reset = ui_render.reset_style,
    } else .{};
    try write_card(FitRows{ .writer = writer, .fit = .{ .width = style.width, .palette = palette }, .locale = locale }, card);
}

/// Returns null when the turn has no evidence. Otherwise the caller owns the
/// notice topic and localized body and releases them with
/// `types.freeSemanticNotice` using the same allocator.
pub fn build_notice(
    alloc: std.mem.Allocator,
    memory: *const types.ExecutionMemory,
    workspace_root: []const u8,
) !?types.SemanticNotice {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const card = try turn_evidence.build(arena.allocator(), memory, workspace_root);
    return build_card_notice(alloc, &card);
}

/// Builds the card notice from an already assembled card, such as one a
/// daemon delivered. `card` is borrowed for the call only: the notice copies
/// every byte it retains. Returns null for an empty card. Otherwise the caller
/// owns the notice and releases it with `types.freeSemanticNotice` using the
/// same allocator; viewers render the body in their own locale.
pub fn build_card_notice(
    alloc: std.mem.Allocator,
    card: *const turn_evidence.Card,
) !?types.SemanticNotice {
    if (card.isEmpty()) return null;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var rows: SemanticRows = .{ .arena = arena.allocator() };
    try write_card(&rows, card);
    const body: LocalizedText = .{ .concat = rows.parts.items };

    const owned_topic = try mem_utils.dupe(alloc, topic);
    errdefer mem_utils.free(alloc, owned_topic);
    return .{
        .topic = owned_topic,
        .tone = .neutral,
        .body = try body.clone(alloc),
        .visibility = .full_only,
    };
}

/// Fits and colors a stored card body at `width` cells behind the viewer's
/// two-cell entry gutter, so the card's title lines up with every other
/// entry's content. Returns owned bytes without a trailing newline.
pub fn render_block(alloc: std.mem.Allocator, body: []const u8, palette: Palette, width: usize) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const gutter: []const u8 = if (width >= 3) status_indent else "";
    const fit: Fit = .{ .width = width - gutter.len, .palette = palette };
    const rows: FitRows = .{ .writer = &out.writer, .fit = fit };
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        out.writer.writeAll(gutter) catch return error.OutOfMemory;
        write_stored_line(rows, line) catch return error.OutOfMemory;
    }
    const written = out.written();
    if (written.len > 0 and written[written.len - 1] == '\n') out.shrinkRetainingCapacity(written.len - 1);
    return out.toOwnedSlice();
}

const Role = enum { none, label, ok, fail, warn, dim };

/// `model` marks raw tool-argument text: its whitespace runs flatten to one
/// space and its ends trim before encoding. Host text keeps its spacing.
/// Both pass through the terminal-safe encoder, which is the identity on
/// already safe text, so a stored row replays byte for byte. `message` is a
/// host catalog label; it replaces `text` and is resolved per sink.
const Piece = struct {
    text: []const u8 = "",
    message: ?LocalizedText = null,
    role: Role = .none,
    model: bool = false,
};

/// The widest row (a command status row) has seven pieces.
const max_row_pieces = 8;

const Fit = struct {
    width: ?usize,
    palette: Palette,
};

/// Writes rows directly to a terminal stream in one locale.
const FitRows = struct {
    writer: *std.Io.Writer,
    fit: Fit,
    /// Only rows with catalog pieces read it; stored rows are already text.
    locale: i18n.Locale = .en,

    fn row(self: FitRows, pieces: []const Piece) std.Io.Writer.Error!void {
        // Catalog labels are short; one stack buffer covers a whole row.
        var scratch: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        var resolved: [max_row_pieces]Piece = undefined;
        for (pieces, resolved[0..pieces.len]) |piece, *dest| {
            dest.* = piece;
            if (piece.message) |message| {
                dest.text = message.render(fixed.allocator(), self.locale) catch return error.WriteFailed;
                dest.message = null;
            }
        }
        try write_row(self.writer, self.fit, resolved[0..pieces.len]);
    }
};

/// Collects rows as a locale-independent body: catalog labels keep their
/// identity and every other piece becomes its encoded stored bytes.
const SemanticRows = struct {
    arena: std.mem.Allocator,
    parts: std.ArrayList(LocalizedText) = .empty,

    fn row(self: *SemanticRows, pieces: []const Piece) std.mem.Allocator.Error!void {
        for (pieces) |piece| {
            if (piece.message) |message| {
                // Format arguments may borrow the caller's stack.
                try self.parts.append(self.arena, try message.clone(self.arena));
                continue;
            }
            var bytes: std.ArrayList(u8) = .empty;
            var tokens: SafeTokens = .init(piece);
            while (tokens.next()) |token| try bytes.appendSlice(self.arena, token);
            try self.parts.append(self.arena, .{ .literal = bytes.items });
        }
        try self.parts.append(self.arena, .{ .literal = "\n" });
    }
};

fn message_text(id: messages.Messages.Msg) LocalizedText {
    return localized_text.text(.ui_transcript, @tagName(id));
}

/// Row shapes in stored form (every row goes through `write_row`): title
/// and section headers at column 0, status rows `  ✓ text`, detail rows
/// `    text`, plain rows `  text`. Encoded card text holds no line break or
/// leading whitespace, so each stored line is one row.
fn write_card(rows: anytype, card: *const turn_evidence.Card) !void {
    if (card.isEmpty()) return;
    try write_header(rows, .{ .message = message_text(.evidence_card_title) });
    if (card.commands.len > 0) {
        try write_header(rows, .{ .message = message_text(.evidence_card_commands) });
        const shown = card.commands[card.commands.len - @min(card.commands.len, max_command_rows) ..];
        const omitted = card.commands.len - shown.len;
        if (omitted > 0) {
            const count = [_]localized_text.Arg{.{ .unsigned = omitted }};
            const id: []const u8 = if (omitted == 1) "evidence_card_omitted_one" else "evidence_card_omitted_many";
            try write_detail(rows, &.{.{ .message = localized_text.format(.ui_transcript, id, &count) }});
        }
        for (shown) |command| try write_command(rows, command);
    }
    if (card.files_changed.len > 0) {
        try write_header(rows, .{ .message = message_text(.evidence_card_files) });
        for (card.files_changed) |path| try rows.row(&.{ .{ .text = status_indent }, .{ .text = path, .model = true } });
    }
}

fn write_command(rows: anytype, command: turn_evidence.CommandRun) !void {
    var code: [1]localized_text.Arg = undefined;
    const Outcome = struct { status: Status, text: LocalizedText };
    const outcome: Outcome = switch (command.exit) {
        .code => |exit_code| blk: {
            code = .{.{ .integer = exit_code }};
            break :blk .{ .status = if (exit_code == 0) .ok else .fail, .text = localized_text.format(.ui_transcript, "exit", &code) };
        },
        .signal => .{ .status = .fail, .text = message_text(.evidence_card_signal) },
        .timeout => .{ .status = .fail, .text = message_text(.timed_out) },
        .unknown => .{ .status = .warn, .text = message_text(.evidence_card_exit_unknown) },
    };
    const label: Piece = .{ .message = outcome.text };
    const separator: Piece = .{ .text = "  " };
    const command_text: Piece = .{ .text = command.command, .model = true };
    if (command.after_last_edit) {
        try write_status(rows, outcome.status, &.{ label, separator, command_text });
    } else {
        try write_status(rows, outcome.status, &.{ label, .{ .message = message_text(.evidence_card_before_last_edit) }, separator, command_text });
    }
}

/// The three row states; the glyph alone carries the meaning without color.
const Status = enum {
    ok,
    fail,
    warn,

    fn glyph(self: Status) []const u8 {
        return switch (self) {
            .ok => "✓",
            .fail => "✗",
            .warn => "!",
        };
    }

    fn role(self: Status) Role {
        return switch (self) {
            .ok => .ok,
            .fail => .fail,
            .warn => .warn,
        };
    }
};

fn write_header(rows: anytype, label: Piece) !void {
    var header = label;
    header.role = .label;
    try rows.row(&.{header});
}

fn write_status(rows: anytype, status: Status, texts: []const Piece) !void {
    var pieces: [max_row_pieces]Piece = undefined;
    pieces[0] = .{ .text = status_indent };
    pieces[1] = .{ .text = status.glyph(), .role = status.role() };
    pieces[2] = .{ .text = " " };
    @memcpy(pieces[3 .. 3 + texts.len], texts);
    try rows.row(pieces[0 .. 3 + texts.len]);
}

fn write_detail(rows: anytype, texts: []const Piece) !void {
    var pieces: [4]Piece = undefined;
    pieces[0] = .{ .text = detail_indent };
    for (texts, 1..) |text, index| {
        pieces[index] = text;
        pieces[index].role = .dim;
    }
    try rows.row(pieces[0 .. 1 + texts.len]);
}

/// Recovers a stored row's shape for coloring. Stored text is already
/// encoded, so it replays as host text. A changed-file path that itself
/// begins with a status glyph only changes that glyph's color.
fn write_stored_line(rows: FitRows, line: []const u8) std.Io.Writer.Error!void {
    if (std.mem.startsWith(u8, line, detail_indent)) {
        return write_detail(rows, &.{.{ .text = line[detail_indent.len..] }});
    }
    if (std.mem.startsWith(u8, line, status_indent)) {
        const rest = line[status_indent.len..];
        inline for (comptime std.enums.values(Status)) |status| {
            const glyph = comptime status.glyph();
            if (std.mem.startsWith(u8, rest, glyph ++ " ")) {
                return write_status(rows, status, &.{.{ .text = rest[glyph.len + 1 ..] }});
            }
        }
        return rows.row(&.{ .{ .text = status_indent }, .{ .text = rest } });
    }
    return write_header(rows, .{ .text = line });
}

/// Writes one row ending in a newline. Pieces are terminal-safe encoded
/// first, so measurement and clipping see exactly the bytes written. A row
/// wider than the fit keeps whole tokens up to one cell before the edge and
/// ends with `…`.
fn write_row(writer: *std.Io.Writer, fit: Fit, pieces: []const Piece) std.Io.Writer.Error!void {
    var total: usize = 0;
    for (pieces) |piece| {
        var tokens: SafeTokens = .init(piece);
        while (tokens.next()) |token| total += display_width.visibleWidth(token);
    }
    const clipped = if (fit.width) |width| total > width else false;
    var budget: ?usize = if (clipped) fit.width.? -| 1 else null;
    for (pieces) |piece| {
        const style = fit.palette.get(piece.role);
        if (style.len > 0) try writer.writeAll(style);
        const exhausted = try write_safe(writer, piece, &budget);
        if (style.len > 0) try writer.writeAll(fit.palette.reset);
        if (exhausted) break;
    }
    if (clipped and fit.width.? > 0) try writer.writeAll("…");
    try writer.writeByte('\n');
}

/// Returns true once the clip budget is spent. An encoded escape such as
/// `\x1b` is one token and is never split.
fn write_safe(writer: *std.Io.Writer, piece: Piece, budget: *?usize) std.Io.Writer.Error!bool {
    var tokens: SafeTokens = .init(piece);
    while (tokens.next()) |token| {
        if (budget.*) |remaining| {
            const token_width = display_width.visibleWidth(token);
            if (token_width > remaining) {
                budget.* = 0;
                return true;
            }
            budget.* = remaining - token_width;
        }
        try writer.writeAll(token);
    }
    return false;
}

/// Yields a piece as terminal-safe tokens under the shared `text_utils`
/// policy: controls, escapes, and invalid UTF-8 become visible `\xNN` or
/// `\u{NNNN}` text. Model text also follows `encodeTerminalSafeInline`
/// whitespace handling (each ASCII whitespace run is one space, ends
/// trimmed), so a tool argument can never break or indent a row.
const SafeTokens = struct {
    text: []const u8,
    flatten: bool,
    index: usize = 0,
    buf: [32]u8 = undefined,

    fn init(piece: Piece) SafeTokens {
        return .{
            .text = if (piece.model) std.mem.trim(u8, piece.text, &std.ascii.whitespace) else piece.text,
            .flatten = piece.model,
        };
    }

    fn next(self: *SafeTokens) ?[]const u8 {
        if (self.index >= self.text.len) return null;
        const start = self.index;
        if (self.flatten and std.ascii.isWhitespace(self.text[start])) {
            while (self.index < self.text.len and std.ascii.isWhitespace(self.text[self.index])) self.index += 1;
            return " ";
        }
        // One valid UTF-8 sequence, or one stray byte, through the shared
        // encoder, so whitespace after an invalid lead byte still flattens.
        const sequence_len = std.unicode.utf8ByteSequenceLength(self.text[start]) catch 1;
        const complete = start + sequence_len <= self.text.len;
        const valid = complete and (if (std.unicode.utf8Decode(self.text[start .. start + sequence_len])) |_| true else |_| false);
        self.index = start + if (valid) sequence_len else 1;
        var out: std.Io.Writer = .fixed(&self.buf);
        var encoder: text_utils.IncrementalTerminalSafeEncoder = .{};
        // Four source bytes encode to at most sixteen bytes; the buffer fits.
        encoder.append(&out, self.text[start..self.index]) catch unreachable;
        encoder.finish(&out) catch unreachable;
        return out.buffered();
    }
};

fn test_render(card: turn_evidence.Card, style: Style) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write_plain(&out.writer, .en, &card, style);
    return out.toOwnedSlice();
}

test "evidence card writes objective sections with status glyphs and no color" {
    const rendered = try test_render(.{
        .commands = &.{
            .{ .command = "zig build", .exit = .{ .code = 1 }, .after_last_edit = false },
            .{ .command = "zig build test", .exit = .{ .code = 0 }, .after_last_edit = true },
            .{ .command = "sleep 99", .exit = .timeout, .after_last_edit = true },
            .{ .command = "true", .exit = .unknown, .after_last_edit = true },
        },
        .files_changed = &.{"src/a.zig"},
    }, .{});
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        "Turn evidence\n" ++
            "Commands\n" ++
            "  ✗ exit 1, before last edit  zig build\n" ++
            "  ✓ exit 0  zig build test\n" ++
            "  ✗ timed out  sleep 99\n" ++
            "  ! exit unknown  true\n" ++
            "Files\n" ++
            "  src/a.zig\n",
        rendered,
    );
    try std.testing.expect(std.mem.findScalar(u8, rendered, 0x1b) == null);
}

test "evidence card empty card writes nothing and failed command reads without color" {
    const empty = try test_render(.{}, .{ .width = 40, .color = true });
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const failed = try test_render(.{ .commands = &.{.{ .command = "make", .exit = .{ .code = 1 }, .after_last_edit = true }} }, .{});
    defer std.testing.allocator.free(failed);
    try std.testing.expect(std.mem.find(u8, failed, "  ✗ exit 1  make\n") != null);
}

test "evidence card fits every row to the width with an ellipsis" {
    const rendered = try test_render(.{
        .commands = &.{.{ .command = "printf 'a very long command line that cannot fit'", .exit = .{ .code = 0 }, .after_last_edit = true }},
        .files_changed = &.{"界界界界界界界界界界界界"},
    }, .{ .width = 20 });
    defer std.testing.allocator.free(rendered);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rendered, "\n"), '\n');
    var clipped: usize = 0;
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidth(line) <= 20);
        if (std.mem.endsWith(u8, line, "…")) clipped += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), clipped);
    try std.testing.expect(std.mem.find(u8, rendered, "  ✓ exit 0  printf …\n") != null);
    // Wide cells are never split; the row stops a whole glyph early.
    try std.testing.expect(std.mem.find(u8, rendered, "  界界界界界界界界…\n") != null);
}

test "evidence card encodes agent text escapes and line breaks" {
    const rendered = try test_render(.{
        .commands = &.{.{ .command = "echo \x1b[31mred\x1b[0m\nrm -rf x\x07", .exit = .{ .code = 0 }, .after_last_edit = true }},
        .files_changed = &.{"\x1b]8;;https://x\x07a\u{202e}b"},
    }, .{ .width = 200 });
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.findScalar(u8, rendered, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, rendered, 0x07) == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(rendered));
    try std.testing.expect(std.mem.find(u8, rendered, "  ✓ exit 0  echo \\x1b[31mred\\x1b[0m rm -rf x\\x07\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "  \\x1b]8;;https://x\\x07a\\u{202e}b\n") != null);
    // An encoded escape token is clipped whole, never mid-token.
    const narrow = try test_render(.{ .files_changed = &.{"ab\x1bcdef"} }, .{ .width = 6 });
    defer std.testing.allocator.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "  ab…\n") != null);
}

test "evidence card caps command rows with an omission count" {
    var commands: [max_command_rows + 3]turn_evidence.CommandRun = undefined;
    var names: [commands.len][8]u8 = undefined;
    for (&commands, &names, 0..) |*command, *name, index| command.* = .{
        .command = try std.fmt.bufPrint(name, "cmd{d}", .{index}),
        .exit = .{ .code = 0 },
        .after_last_edit = true,
    };
    const rendered = try test_render(.{ .commands = &commands }, .{});
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "Commands\n    … 3 earlier commands\n  ✓ exit 0  cmd3\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "cmd2\n") == null);
    try std.testing.expect(std.mem.endsWith(u8, rendered, "  ✓ exit 0  cmd10\n"));
    try std.testing.expectEqual(@as(usize, max_command_rows), std.mem.count(u8, rendered, "✓ exit 0"));

    const one = try test_render(.{ .commands = commands[0 .. max_command_rows + 1] }, .{});
    defer std.testing.allocator.free(one);
    try std.testing.expect(std.mem.find(u8, one, "    … 1 earlier command\n") != null);
}

test "evidence card stored body repaints behind the gutter and colors only glyph roles" {
    const card: turn_evidence.Card = .{
        .commands = &.{.{ .command = "make\x1b", .exit = .{ .code = 2 }, .after_last_edit = true }},
        .files_changed = &.{"! odd.txt"},
    };
    const stored = try test_render(card, .{});
    defer std.testing.allocator.free(stored);
    const repainted = try render_block(std.testing.allocator, stored, .{}, 200);
    defer std.testing.allocator.free(repainted);
    // Every stored row repaints unchanged, one gutter deeper.
    var stored_rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, stored, "\n"), '\n');
    var repainted_rows = std.mem.splitScalar(u8, repainted, '\n');
    while (stored_rows.next()) |row| {
        const painted = repainted_rows.next().?;
        try std.testing.expect(std.mem.startsWith(u8, painted, "  "));
        try std.testing.expectEqualStrings(row, painted[2..]);
    }
    try std.testing.expect(repainted_rows.next() == null);

    const palette: Palette = .{ .label = "<L>", .ok = "<G>", .fail = "<R>", .warn = "<W>", .dim = "<D>", .reset = "</>" };
    const colored = try render_block(std.testing.allocator, stored, palette, 200);
    defer std.testing.allocator.free(colored);
    try std.testing.expect(std.mem.find(u8, colored, "  <L>Commands</>\n") != null);
    try std.testing.expect(std.mem.find(u8, colored, "    <R>✗</> exit 2  make\\x1b\n") != null);
}

test "evidence card block stays inside the width behind its gutter" {
    const stored = try test_render(.{
        .commands = &.{.{ .command = "printf 'a very long command line that cannot fit'", .exit = .{ .code = 0 }, .after_last_edit = true }},
        .files_changed = &.{"界界界界界界界界界界界界"},
    }, .{});
    defer std.testing.allocator.free(stored);
    for ([_]usize{ 40, 20, 3, 2 }) |width| {
        const block = try render_block(std.testing.allocator, stored, .{}, width);
        defer std.testing.allocator.free(block);
        var rows = std.mem.splitScalar(u8, block, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(display_width.visibleWidth(row) <= width);
            if (width >= 3) try std.testing.expect(std.mem.startsWith(u8, row, "  "));
        }
    }
}

fn check_notice_allocation_failure(alloc: std.mem.Allocator, memory: *const types.ExecutionMemory) !void {
    const notice = (try build_notice(alloc, memory, "/workspace")).?;
    types.freeSemanticNotice(alloc, notice);
}

test "evidence card notice is full-only, null without evidence, and frees on failure" {
    var calls = [_]types.ToolCall{.{ .id = "edit", .name = "write_file", .arguments_json = "{\"path\":\"/workspace/a.zig\",\"content\":\"x\"}" }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("edit"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const memory: types.ExecutionMemory = .{ .tool_steps = &steps };
    const notice = (try build_notice(std.testing.allocator, &memory, "/workspace")).?;
    defer types.freeSemanticNotice(std.testing.allocator, notice);
    try std.testing.expect(is_card_notice(notice.topic));
    try std.testing.expectEqual(types.NoticeVisibility.full_only, notice.visibility);
    const en = try notice.body.render(std.testing.allocator, .en);
    defer std.testing.allocator.free(en);
    try std.testing.expectEqualStrings("Turn evidence\nFiles\n  a.zig\n", en);
    // The retained body keeps catalog identity, so each viewer locale renders it.
    const zh = try notice.body.render(std.testing.allocator, .zh);
    defer std.testing.allocator.free(zh);
    try std.testing.expectEqualStrings("本轮证据\n文件\n  a.zig\n", zh);

    const empty: types.ExecutionMemory = .{};
    try std.testing.expect(try build_notice(std.testing.allocator, &empty, "/workspace") == null);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, check_notice_allocation_failure, .{&memory});
}

test "evidence card notice from a card matches the execution memory builder in every locale" {
    const alloc = std.testing.allocator;
    var calls = [_]types.ToolCall{
        .{ .id = "edit", .name = "write_file", .arguments_json = "{\"path\":\"/workspace/a.zig\",\"content\":\"x\"}" },
        .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"zig build test\"}" },
    };
    var results: [calls.len]types.PersistedToolResult = undefined;
    for (&results, calls) |*result, call| result.* = .{
        .tool_call_id = @constCast(call.id),
        .tool_name = @constCast(call.name),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const memory: types.ExecutionMemory = .{ .tool_steps = &steps };

    const from_memory = (try build_notice(alloc, &memory, "/workspace")).?;
    defer types.freeSemanticNotice(alloc, from_memory);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const card = try turn_evidence.build(arena.allocator(), &memory, "/workspace");
    const from_card = (try build_card_notice(alloc, &card)).?;
    defer types.freeSemanticNotice(alloc, from_card);

    try std.testing.expectEqualStrings(from_memory.topic, from_card.topic);
    try std.testing.expectEqual(from_memory.tone, from_card.tone);
    try std.testing.expectEqual(from_memory.visibility, from_card.visibility);
    for (std.meta.tags(i18n.Locale)) |locale| {
        const expected = try from_memory.body.render(alloc, locale);
        defer alloc.free(expected);
        const actual = try from_card.body.render(alloc, locale);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        // The stored body equals the unclipped, uncolored terminal card.
        var plain: std.Io.Writer.Allocating = .init(alloc);
        defer plain.deinit();
        try write_plain(&plain.writer, locale, &card, .{});
        try std.testing.expectEqualStrings(plain.written(), actual);
    }
    try std.testing.expect(try build_card_notice(alloc, &.{}) == null);
}

fn check_card_notice_allocation_failure(alloc: std.mem.Allocator, card: *const turn_evidence.Card) !void {
    const notice = (try build_card_notice(alloc, card)).?;
    types.freeSemanticNotice(alloc, notice);
}

test "evidence card notice from a card copies borrowed bytes and escapes agent text" {
    const alloc = std.testing.allocator;
    var command = "make\x1b[31m".*;
    var path = "src/a.zig".*;
    const commands = [_]turn_evidence.CommandRun{.{ .command = &command, .exit = .{ .code = 2 }, .after_last_edit = false }};
    const files = [_][]const u8{&path};
    const card: turn_evidence.Card = .{
        .commands = &commands,
        .files_changed = &files,
    };

    var expected: [std.meta.tags(i18n.Locale).len][]u8 = undefined;
    for (std.meta.tags(i18n.Locale), &expected) |locale, *bytes| {
        var plain: std.Io.Writer.Allocating = .init(alloc);
        errdefer plain.deinit();
        try write_plain(&plain.writer, locale, &card, .{});
        bytes.* = try plain.toOwnedSlice();
    }
    defer for (expected) |bytes| alloc.free(bytes);

    const notice = (try build_card_notice(alloc, &card)).?;
    defer types.freeSemanticNotice(alloc, notice);
    // Overwrite every borrowed input; the notice must not alias any of them.
    for ([_][]u8{ &command, &path }) |bytes| @memset(bytes, 'X');

    for (std.meta.tags(i18n.Locale), expected) |locale, bytes| {
        const rendered = try notice.body.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(bytes, rendered);
        try std.testing.expect(std.mem.findScalar(u8, rendered, 0x1b) == null);
        try std.testing.expect(std.mem.find(u8, rendered, "make\\x1b[31m") != null);
        try std.testing.expect(std.mem.find(u8, rendered, i18n.ui_transcript.text(locale, .evidence_card_title)) != null);
    }
    const zh = try notice.body.render(alloc, .zh);
    defer alloc.free(zh);
    try std.testing.expect(std.mem.find(u8, zh, "退出码 2") != null);
    try std.testing.checkAllAllocationFailures(alloc, check_card_notice_allocation_failure, .{&card});
}
