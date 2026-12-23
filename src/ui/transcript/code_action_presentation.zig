const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const i18n = @import("../../core/i18n/i18n.zig");

pub const CallState = enum { running, completed, failed };
pub const Call = struct {
    tool_name: []const u8,
    /// Already formatted by the ordinary tool presentation helpers.
    phrase: []const u8,
    state: CallState,
    /// Compact result hint after the target: a failure cause or an exit code.
    hint: ?[]const u8 = null,
    /// Settled live duration; recorded calls have none.
    duration_ms: ?u64 = null,
    /// A collapsed action's single row: `phrase` is the whole target.
    summary_row: bool = false,
};
pub const Style = struct {
    locale: i18n.Locale = .en,
    marker: []const u8 = "",
    success: []const u8 = "",
    failure: []const u8 = "",
    dim: []const u8 = "",
    reset: []const u8 = "",
};

/// Display column (one-based) of every call row's status glyph after the
/// `  ├ ` rail; the running spinner overlay animates this cell.
pub const glyph_col: u16 = 5;

pub fn shortName(locale: i18n.Locale, tool_name: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_name, "run_command")) return i18n.ui_transcript.text(locale, .shell);
    for ([_][]const u8{ "_files", "_file" }) |suffix| {
        if (std.mem.endsWith(u8, tool_name, suffix)) {
            const name = tool_name[0 .. tool_name.len - suffix.len];
            inline for (.{ "read", "write", "edit", "list", "search" }) |known| {
                if (std.mem.eql(u8, name, known)) return i18n.ui_transcript.text(locale, @field(i18n.ui_transcript.Messages.Msg, known));
            }
            return name;
        }
    }
    return tool_name;
}

/// Caller owns the phrase. Delegation identities live in the ordinary action
/// label, not its argument suffix, so preserve that typed helper's full target.
pub fn subagentIdentityPhrase(alloc: std.mem.Allocator, locale: i18n.Locale, call: types.ToolCall) !?[]u8 {
    const identity = (try tool_presentation.subagentAction(alloc, locale, call, .identity)) orelse return null;
    errdefer identity.deinit(alloc);
    if (identity.detail.len == 0) {
        mem_utils.free(alloc, identity.detail);
        return identity.label;
    }
    const gap = tool_presentation.subagent_row_gap;
    const label_len = identity.label.len;
    const phrase = try alloc.realloc(identity.label, label_len + gap.len + identity.detail.len);
    @memcpy(phrase[label_len..][0..gap.len], gap);
    @memcpy(phrase[label_len + gap.len ..], identity.detail);
    mem_utils.free(alloc, identity.detail);
    return phrase;
}

/// The calls of one code action as a tree under the preceding prose, in call
/// order, with no header for the wrapper itself; no trailing newline. Every
/// row starts with the 4-cell rail `  ├ ` (`  └ ` on the last row), so each
/// status glyph, including the running `▸` the spinner animates, sits in
/// `glyph_col`. A settled duration is right-aligned to `cols`.
pub fn writeBlock(writer: *std.Io.Writer, calls: []const Call, cols: u16, style: Style) !void {
    var name_width: usize = 0;
    var target_width: usize = 0;
    for (calls) |call| {
        name_width = @max(name_width, inlineWidth(shortName(style.locale, call.tool_name)));
        target_width = @max(target_width, inlineWidth(callTarget(call)));
    }
    // Hints line up in one column unless a long target would push them far right.
    target_width = @min(target_width, max_aligned_target_cells);
    for (calls, 0..) |call, index| {
        if (index > 0) try writer.writeByte('\n');
        var remaining: usize = cols;
        try writePart(writer, "  ", &remaining);
        try writer.writeAll(style.dim);
        try writePart(writer, if (index + 1 == calls.len) "└" else "├", &remaining);
        try writer.writeAll(style.reset);
        try writePart(writer, " ", &remaining);
        try writeCall(writer, call, name_width, target_width, remaining, style);
    }
}

const max_aligned_target_cells: usize = 36;

fn writeDuration(buf: []u8, ms: u64) []const u8 {
    if (ms < 60_000) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ ms / 1000, (ms % 1000) / 100 }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}m{d}s", .{ ms / 60_000, (ms % 60_000) / 1000 }) catch unreachable;
}

fn failedOutcome(outcome: ?types.ToolOutcomeKind) bool {
    const value = outcome orelse return false;
    return value != .completed and value != .deferred;
}

/// The card's own lifecycle row, kept for the full transcript.
pub fn formatStatusLine(alloc: std.mem.Allocator, summary: []const u8, outcome: ?types.ToolOutcomeKind, style: Style) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var remaining: usize = std.math.maxInt(u16);
    try writeHeaderText(&out.writer, summary, outcome, &remaining, style);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// The summary of a stored card row after its outcome glyph. Borrows `line`;
/// remaining styles are dropped when the summary is written.
pub fn statusSummary(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index < line.len and line[index] == 0x1b) index = display_width.ansiSequenceEnd(line, index);
    if (index < line.len) index += display_width.displayUnitAt(line, index).byte_len;
    while (index < line.len and line[index] == 0x1b) index = display_width.ansiSequenceEnd(line, index);
    return std.mem.trim(u8, line[index..], " \r\n");
}

fn writeHeaderText(writer: *std.Io.Writer, summary: []const u8, outcome: ?types.ToolOutcomeKind, remaining: *usize, style: Style) !void {
    const failed = failedOutcome(outcome);
    const glyph = if (outcome == .completed) "✓" else if (failed) "✗" else "▸";
    const marker_style = if (outcome == .completed) style.success else if (failed) style.failure else style.marker;
    try writer.writeAll(marker_style);
    try writePart(writer, glyph, remaining);
    try writer.writeAll(style.reset);
    if (summary.len == 0) return;
    try writePart(writer, " ", remaining);
    try writePart(writer, summary, remaining);
    try writer.writeAll(style.reset);
}

fn writeCall(writer: *std.Io.Writer, call: Call, name_width: usize, target_column: usize, width: usize, style: Style) !void {
    var remaining = width;
    const marker_style = switch (call.state) {
        .running => style.marker,
        .completed => style.success,
        .failed => style.failure,
    };
    try writer.writeAll(marker_style);
    try writePart(writer, switch (call.state) {
        .running => "▸",
        .completed => "✓",
        .failed => "✗",
    }, &remaining);
    try writer.writeAll(style.reset);
    try writePart(writer, " ", &remaining);
    const name = shortName(style.locale, call.tool_name);
    try writePart(writer, name, &remaining);
    const padding = @min(name_width -| inlineWidth(name), remaining);
    try writer.splatByteAll(' ', padding);
    remaining -= padding;
    try writePart(writer, "  ", &remaining);

    var duration_buf: [24]u8 = undefined;
    const duration = if (call.duration_ms) |ms| writeDuration(&duration_buf, ms) else "";
    // The duration column survives narrow widths as long as a few target
    // cells remain; otherwise the target wins.
    const duration_reserved = if (duration.len > 0 and remaining >= duration.len + 2 + 8) duration.len + 2 else 0;
    const hint = call.hint orelse "";
    const hint_reserved = if (hint.len > 0) @min(remaining -| duration_reserved, 2 + @min(inlineWidth(hint), 48)) else 0;
    const target_budget = remaining -| (duration_reserved + hint_reserved);
    const target_width = try writeInline(writer, callTarget(call), target_budget);
    remaining -= target_width;
    if (hint.len > 0 and hint_reserved > 0) {
        const align_pad = @min(target_column -| target_width, target_budget -| target_width);
        try writer.splatByteAll(' ', align_pad);
        remaining -= align_pad;
        try writePart(writer, "  ", &remaining);
        try writer.writeAll(if (call.state == .failed) style.failure else style.dim);
        remaining -= try writeInline(writer, hint, @min(remaining -| duration_reserved, hint_reserved -| 2));
        try writer.writeAll(style.reset);
    }
    if (duration_reserved > 0) {
        try writer.splatByteAll(' ', remaining - duration.len);
        try writer.writeAll(style.dim);
        try writer.writeAll(duration);
    }
    try writer.writeAll(style.reset);
}

/// Returns the target from an existing styled or plain tool summary; it never
/// interprets tool arguments or invents a second argument presentation.
pub fn callTarget(call: Call) []const u8 {
    if (call.summary_row) return call.phrase;
    var phrase = std.mem.trim(u8, call.phrase, " \t\r\n");
    while (phrase.len > 0 and phrase[0] == 0x1b) phrase = phrase[display_width.ansiSequenceEnd(phrase, 0)..];
    const marker_end = display_width.statusPrefixEnd(phrase);
    if (marker_end > 0 and (std.mem.startsWith(u8, phrase, "●") or std.mem.startsWith(u8, phrase, "■") or std.mem.startsWith(u8, phrase, "⊘") or std.mem.startsWith(u8, phrase, "↻"))) phrase = phrase[marker_end..];
    if (std.mem.eql(u8, call.tool_name, "subagent")) return phrase;
    const target = if (std.mem.find(u8, phrase, "\x1b[0m ")) |split|
        phrase[split + "\x1b[0m ".len ..]
    else if (std.mem.findScalar(u8, phrase, ' ')) |split|
        phrase[split + 1 ..]
    else
        "";
    if (call.state == .failed) if (call.hint) |hint| {
        if (std.mem.find(u8, target, ": ")) |split| {
            if (std.mem.startsWith(u8, std.mem.trim(u8, target[split + 2 ..], " \t\r\n"), hint)) return target[0..split];
        }
    };
    return target;
}

fn formatBlock(alloc: std.mem.Allocator, calls: []const Call, cols: u16, style: Style) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writeBlock(&out.writer, calls, cols, style);
    return out.toOwnedSlice();
}

pub fn commandFailureReason(alloc: std.mem.Allocator, locale: i18n.Locale, presentation: ?types.CommandProcessPresentation) !?[]u8 {
    return switch (presentation orelse return null) {
        .exit_code => |code| if (code == 0) null else try i18n.ui_transcript.allocFormat(alloc, locale, .exit, .{code}),
        .signal => |signal| try i18n.ui_transcript.allocFormat(alloc, locale, .signal, .{signal}),
        .timed_out => try mem_utils.dupe(alloc, i18n.ui_transcript.text(locale, .timed_out)),
        .output_capture_failed => try mem_utils.dupe(alloc, i18n.ui_transcript.text(locale, .capture_failed)),
    };
}

/// The caller owns the returned terminal-safe, short first-line reason. A
/// leading `<tool> failed: ` is dropped and only the first sentence is kept:
/// later sentences are retry guidance for the model, shown in full detail.
pub fn failureReason(alloc: std.mem.Allocator, locale: i18n.Locale, result: ?[]const u8) ![]u8 {
    const raw = result orelse return mem_utils.dupe(alloc, i18n.ui_transcript.text(locale, .interrupted));
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    defer if (parsed) |value| value.deinit();
    var reason = raw;
    if (parsed) |value| {
        if (value.value == .object) {
            const object = value.value.object;
            if (object.get("error")) |failure| {
                if (failure == .string) reason = failure.string;
                if (failure == .object) {
                    if (failure.object.get("code")) |code| {
                        if (code == .string) reason = code.string;
                    }
                    if (failure.object.get("problems")) |problems| {
                        if (problems == .array and problems.array.items.len > 0 and problems.array.items[0] == .string) reason = problems.array.items[0].string;
                    }
                    if (failure.object.get("message")) |message| {
                        if (message == .string) reason = message.string;
                    }
                }
            } else if (object.get("message")) |message| {
                if (message == .string) reason = message.string;
            }
        }
    }
    var lines = std.mem.splitScalar(u8, reason, '\n');
    while (lines.next()) |line| {
        const trimmed = firstSentence(withoutToolPrefix(std.mem.trim(u8, line, " \t\r")));
        if (trimmed.len == 0) continue;
        const encoded = try text_utils.encodeTerminalSafeInline(alloc, trimmed, 93);
        if (!encoded.truncated) return encoded.bytes;
        errdefer mem_utils.free(alloc, encoded.bytes);
        const length = encoded.bytes.len;
        const bytes = try alloc.realloc(encoded.bytes, length + "…".len);
        @memcpy(bytes[length..], "…");
        return bytes;
    }
    return mem_utils.dupe(alloc, i18n.ui_transcript.text(locale, .interrupted));
}

fn withoutToolPrefix(text: []const u8) []const u8 {
    const marker = " failed: ";
    const at = std.mem.find(u8, text, marker) orelse return text;
    for (text[0..at]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return text;
    }
    return if (at == 0) text else text[at + marker.len ..];
}

fn firstSentence(text: []const u8) []const u8 {
    const end = std.mem.find(u8, text, ". ") orelse return text;
    return text[0 .. end + 1];
}

const Token = struct { bytes: []const u8, width: usize };

/// Flatten whitespace and discard presentation escapes before width clipping.
/// Line breaks and lone spaces read as one space; a run of two or more plain
/// spaces is the two-cell value gap composed labels (`name  task`) carry.
/// Invalid bytes use the same terminal-safe encoder as ordinary tool output.
const InlineText = struct {
    text: []const u8,
    index: usize = 0,
    encoded: [12]u8 = undefined,

    fn init(text: []const u8) InlineText {
        return .{ .text = std.mem.trim(u8, text, " \t\r\n") };
    }

    fn next(self: *InlineText) ?Token {
        while (self.index < self.text.len) {
            const index = self.index;
            const byte = self.text[index];
            if (byte == 0x1b) {
                self.index = display_width.ansiSequenceEnd(self.text, index);
                continue;
            }
            if (std.ascii.isWhitespace(byte)) {
                var spaces_only = true;
                while (self.index < self.text.len and std.ascii.isWhitespace(self.text[self.index])) : (self.index += 1) {
                    if (self.text[self.index] != ' ') spaces_only = false;
                }
                if (self.index == self.text.len) return null;
                if (spaces_only and self.index - index >= 2) return .{ .bytes = "  ", .width = 2 };
                return .{ .bytes = " ", .width = 1 };
            }
            const unit = display_width.displayUnitAt(self.text, index);
            const bytes = self.text[index .. index + unit.byte_len];
            if (text_utils.isTerminalSafe(bytes)) {
                self.index += unit.byte_len;
                return .{ .bytes = bytes, .width = unit.cell_width };
            }
            var encoded_writer: std.Io.Writer = .fixed(&self.encoded);
            var encoder: text_utils.IncrementalTerminalSafeEncoder = .{};
            encoder.append(&encoded_writer, self.text[index .. index + 1]) catch unreachable;
            encoder.finish(&encoded_writer) catch unreachable;
            self.index += 1;
            const encoded = encoded_writer.buffered();
            return .{ .bytes = encoded, .width = encoded.len };
        }
        return null;
    }
};

fn inlineWidth(text: []const u8) usize {
    var tokens = InlineText.init(text);
    var width: usize = 0;
    while (tokens.next()) |token| width +|= token.width;
    return width;
}

fn writeInline(writer: *std.Io.Writer, text: []const u8, width: usize) !usize {
    if (width == 0) return 0;
    var probe = InlineText.init(text);
    var total: usize = 0;
    while (probe.next()) |token| {
        total +|= token.width;
        if (total > width) break;
    }
    const clipped = total > width;
    const budget = if (clipped) width - 1 else width;
    var tokens = InlineText.init(text);
    var used: usize = 0;
    while (tokens.next()) |token| {
        if (token.width > budget -| used) break;
        try writer.writeAll(token.bytes);
        used += token.width;
    }
    if (clipped) {
        try writer.writeAll("…");
        used += 1;
    }
    return used;
}

fn writePart(writer: *std.Io.Writer, text: []const u8, remaining: *usize) !void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        const length = @min(text.len, remaining.*);
        try writer.writeAll(text[0..length]);
        remaining.* -= length;
        return;
    }
    remaining.* -= try writeInline(writer, text, remaining.*);
}

test "code call rows clip targets at narrow widths and keep the hint and duration columns" {
    const alloc = std.testing.allocator;
    const calls = [_]Call{
        .{ .tool_name = "read_file", .phrase = "Reading " ++ "界" ** 60 ++ "\nsecond line", .state = .failed, .hint = "FileNotFound", .duration_ms = 300 },
        .{ .tool_name = "read_file", .phrase = "Reading 地图/" ++ "界" ** 40, .state = .completed, .duration_ms = 61_000 },
    };
    for ([_]u16{ 35, 36, 50 }) |cols| {
        const bytes = try formatBlock(alloc, &calls, cols, .{ .failure = "\x1b[31m", .dim = "\x1b[2m", .reset = "\x1b[0m" });
        defer alloc.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            try std.testing.expectEqual(@as(usize, cols), display_width.visibleWidthIgnoringAnsi(line));
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
            try std.testing.expect(std.mem.find(u8, line, "second line") == null);
            try std.testing.expect(std.mem.find(u8, line, "…") != null);
        }
        try std.testing.expectEqual(@as(usize, 2), count);
        try std.testing.expect(std.mem.find(u8, bytes, "FileNotFound") != null);
        try std.testing.expect(std.mem.find(u8, bytes, "0.3s") != null);
        try std.testing.expect(std.mem.endsWith(u8, bytes, "1m1s\x1b[0m"));
    }
}

test "code flow failure reasons extract structured errors and never expose later output" {
    const alloc = std.testing.allocator;
    const reason = try failureReason(alloc, .en, "{\"error\":{\"message\":\"File not found\\nPRIVATE_OUTPUT\"}}");
    defer alloc.free(reason);
    try std.testing.expectEqualStrings("File not found", reason);
    const request_reason = try failureReason(alloc, .en, "{\"error\":{\"code\":\"invalid_shell_request\",\"problems\":[\"request.action is required\",\"PRIVATE_LATER_PROBLEM\"]}}");
    defer alloc.free(request_reason);
    try std.testing.expectEqualStrings("request.action is required", request_reason);
}

test "failure reasons drop the tool prefix and model-facing retry guidance" {
    const alloc = std.testing.allocator;
    const reason = try failureReason(alloc, .en, "edit_file failed: old_string not found in file. Re-read the file to see its current contents; if the change is already applied, do not retry this edit.");
    defer alloc.free(reason);
    try std.testing.expectEqualStrings("old_string not found in file.", reason);
    const plain = try failureReason(alloc, .en, "permission denied: /etc/hosts");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("permission denied: /etc/hosts", plain);
}

test "code flow failed styled targets retain argument colons" {
    const alloc = std.testing.allocator;
    const calls = [_]Call{.{
        .tool_name = "read_file",
        .phrase = "● Reading\x1b[0m \x1b[2mfile: name.zig\x1b[0m",
        .state = .failed,
        .hint = "FileNotFound",
    }};
    const bytes = try formatBlock(alloc, &calls, 80, .{});
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "file: name.zig") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "FileNotFound") != null);
    try std.testing.expect(std.mem.findScalar(u8, bytes, 0x1b) == null);
}

test "i18n code action rows align CJK names and truncate on cell boundaries" {
    const alloc = std.testing.allocator;
    const calls = [_]Call{
        .{ .tool_name = "read_file", .phrase = "Read src/文件.zig", .state = .completed },
        .{ .tool_name = "run_command", .phrase = "Ran echo raw", .state = .failed, .hint = "RAW_ERROR" },
    };
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        for ([_]u16{ 8, 19, 43 }) |cols| {
            const bytes = try formatBlock(alloc, &calls, cols, .{ .locale = locale });
            defer alloc.free(bytes);
            try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| try std.testing.expect(display_width.visibleWidth(line) <= cols);
        }
    }
}
