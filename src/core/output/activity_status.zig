const std = @import("std");
const types = @import("../shared/types.zig");
const display_width = @import("../shared/display_width.zig");
const line_break = @import("../shared/line_break.zig");
const i18n = @import("../i18n/i18n.zig");

const StreamState = types.StreamState;
const compaction_activity = @import("compaction_activity.zig");
const ActivityProjection = @import("activity_runtime.zig").ActivityProjection;

/// Selects the display clock without changing the underlying turn or its accounting.
pub fn compactionClock(stream: StreamState, operation: compaction_activity.Operation) StreamState {
    return if (operation.origin == .manual)
        .{ .turn_started_ms = operation.started_at_ms }
    else
        stream;
}

/// Borrows either static feedback or the caller's label buffer.
pub fn compactionProjection(
    buf: []u8,
    snapshot: compaction_activity.Snapshot,
    stream: StreamState,
    now_ms: i64,
    locale: i18n.Locale,
) ActivityProjection {
    const op = snapshot.operation orelse return .none;
    const message = compactionLabel(snapshot, now_ms) orelse return .none;
    const label = switch (message) {
        inline else => |msg| i18n.output.text(locale, msg),
    };
    if (op.phase == .terminal) return .{ .turn_thinking = .{
        .label = label,
        .tone = switch (op.phase.terminal.outcome) {
            .failed => .danger,
            .busy => .warning,
            .succeeded, .no_op, .cancelled => .neutral,
        },
    } };
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(label) catch return .{ .turn_thinking = .{ .label = label } };
    appendClock(&out, compactionClock(stream, op), now_ms) catch {};
    return .{ .turn_thinking = .{ .label = out.buffered() } };
}

/// Shared semantic identity for terminal and protocol status producers.
/// Visibility and error provenance are decided once, before localization.
pub fn compactionLabel(snapshot: compaction_activity.Snapshot, now_ms: i64) ?i18n.output.Msg {
    const op = snapshot.operation orelse return null;
    if (!op.visible(now_ms)) return null;
    return switch (op.phase) {
        .preparing => .activity_compaction_preparing,
        .running => |stage| if (stage == .preparation) .activity_compaction_preparing else .activity_compacting,
        .stopping => .activity_compaction_stopping,
        .terminal => |feedback| compactionFeedbackLabel(feedback),
    };
}

fn compactionFeedbackLabel(feedback: compaction_activity.Feedback) ?i18n.output.Msg {
    if (feedback.publication == .uncertain) return .activity_compaction_uncertain;
    if (feedback.publication == .committed) return .activity_compaction_committed;
    if (feedback.outcome == .failed) {
        if (feedback.err) |err| {
            switch (err) {
                error.CompactionAuthenticationRejected => return .activity_compaction_authentication,
                error.ContextCapacityExceeded => return .activity_compaction_capacity,
                else => {},
            }
        }
    }
    return switch (feedback.outcome) {
        .succeeded => null,
        .no_op => .activity_compaction_empty,
        .busy => .activity_compaction_busy,
        .cancelled => .activity_compaction_cancelled,
        .failed => if (feedback.stage == .preparation) .activity_compaction_not_started else .activity_compaction_failed,
    };
}

const ActivityPart = struct {
    count: usize,
    singular: i18n.output.Msg,
    plural: i18n.output.Msg,
};

fn streamStatusVerb(stream: StreamState, locale: i18n.Locale) []const u8 {
    return switch (stream.last_activity_kind orelse return i18n.output.text(locale, .activity_thinking_lower)) {
        .list => i18n.output.text(locale, .activity_listing),
        .read => i18n.output.text(locale, .activity_reading),
        .write => i18n.output.text(locale, .activity_writing),
        .edit => i18n.output.text(locale, .activity_editing),
        .command => i18n.output.text(locale, .activity_running_lower),
        .subagent => i18n.output.text(locale, .activity_delegating),
        .open => i18n.output.text(locale, .activity_opening),
        .visual => i18n.output.text(locale, .activity_rendering_visual),
        .ask => i18n.output.text(locale, .activity_asking),
        .desktop => i18n.output.text(locale, .activity_controlling_desktop),
    };
}

/// What the turn is doing right now beyond its phase: a code-mode program
/// being written, one running code call, the turn's first running tool as
/// its plain status phrase (`Running zig build`, `Reading main.zig`), or a
/// wait on subagents whose own rows report their work. Slices are borrowed
/// for the frame.
pub const TurnActivity = union(enum) {
    phase,
    writing_code,
    call: struct { tool: []const u8, target: []const u8 },
    tool: []const u8,
    waiting_for_agents,
};

/// The planner's current step, one-based, within `total` steps.
pub const TurnStep = struct { index: u16, total: u16 };

pub const TurnStatus = struct {
    locale: i18n.Locale = .en,
    activity: TurnActivity = .phase,
    step: ?TurnStep = null,
    /// The planner is still drafting the turn's steps; a thinking turn
    /// reads `Planning` instead of a separate progress row.
    planning: bool = false,
    /// Append the interrupt hint while it fits.
    interrupt_hint: bool = false,
};

fn phaseVerb(phase: types.TurnPhase, planning: bool, locale: i18n.Locale) []const u8 {
    return switch (phase) {
        .thinking => if (planning) i18n.output.text(locale, .activity_planning) else i18n.output.text(locale, .activity_thinking),
        .generating => i18n.output.text(locale, .activity_answering),
        .running => i18n.output.text(locale, .activity_running),
        .waiting_for_subagent => i18n.output.text(locale, .activity_waiting_helper),
    };
}

/// Separator between the activity and each meta segment: two cells group
/// independent values without punctuation.
const meta_separator = "  ";
/// Active work stops on a double Esc (see `gesture_state.pressEscapeInterrupt`).
fn interruptHint(locale: i18n.Locale) []const u8 {
    return i18n.output.text(locale, .activity_interrupt_hint);
}
/// Shared minimum for an activity row, including its two-cell glyph slot.
/// Both the turn activity and live status band drop metadata to protect it.
pub const protected_activity_cells: usize = 24;

pub fn buildTurnLabel(buf: []u8, stream: StreamState, now_ms: i64, locale: i18n.Locale) ?[]const u8 {
    return buildTurnStatusLabel(buf, stream, .{ .locale = locale }, now_ms, 0);
}

/// `• Running  python -m pytest  step 2/5  0:47  esc esc to interrupt`:
/// the activity, then step, turn clock, and interrupt hint right after it.
/// When `cols` (0 is unbounded) is too narrow the hint drops before the
/// activity is cut at all; the clock, then the step, drop only to keep the
/// activity's protected width; the activity clips with `…` last. Null
/// while a native tool owns the activity row.
pub fn buildTurnStatusLabel(buf: []u8, stream: StreamState, status: TurnStatus, now_ms: i64, cols: u16) ?[]const u8 {
    if (stream.last_activity_kind != null) return null;
    var step_buf: [32]u8 = undefined;
    var clock_buf: [32]u8 = undefined;
    var segments: [3][]const u8 = undefined;
    var segment_count: usize = 0;
    if (status.step) |step| {
        segments[segment_count] = std.fmt.bufPrint(&step_buf, "{s}{d}/{d}", .{ i18n.output.text(status.locale, .activity_step_prefix), step.index, step.total }) catch "";
        segment_count += 1;
    }
    var clock: std.Io.Writer = .fixed(&clock_buf);
    appendClock(&clock, stream, now_ms) catch {};
    if (clock.end > 0) {
        segments[segment_count] = clock.buffered()[meta_separator.len..];
        segment_count += 1;
    }
    if (status.interrupt_hint) {
        segments[segment_count] = interruptHint(status.locale);
        segment_count += 1;
    }

    var left_buf: [512]u8 = undefined;
    var left: std.Io.Writer = .fixed(&left_buf);
    left.writeAll("• ") catch {};
    switch (status.activity) {
        .phase => left.writeAll(phaseVerb(stream.phase, status.planning, status.locale)) catch {},
        .writing_code => left.writeAll(i18n.output.text(status.locale, .activity_writing_code)) catch {},
        .call => |call| {
            left.print("{s}  ", .{i18n.output.text(status.locale, .activity_running)}) catch {};
            if (!std.mem.eql(u8, call.tool, "shell")) {
                writeVisible(&left, call.tool) catch {};
                left.writeByte(' ') catch {};
            }
            writeVisible(&left, call.target) catch {};
        },
        .tool => |phrase| writeVisible(&left, phrase) catch {},
        .waiting_for_agents => left.writeAll(i18n.output.text(status.locale, .activity_waiting_agents)) catch {},
    }
    const left_text = std.mem.trimEnd(u8, left.buffered(), " ");
    const left_cells = display_width.visibleWidth(left_text);

    // The hint drops before any of the activity does; the clock, then the
    // step, drop only until the activity keeps its protected width.
    var kept = segment_count;
    var room: usize = std.math.maxInt(usize);
    if (cols > 0) {
        const separator_cells = display_width.visibleWidth(meta_separator);
        var meta_cells: usize = 0;
        for (segments[0..kept]) |segment| meta_cells += separator_cells + display_width.visibleWidth(segment);
        if (status.interrupt_hint and left_cells + meta_cells > cols) {
            kept -= 1;
            meta_cells -= separator_cells + display_width.visibleWidth(segments[kept]);
        }
        const min_left = @min(left_cells, protected_activity_cells);
        while (kept > 0 and min_left + meta_cells > cols) {
            kept -= 1;
            meta_cells -= separator_cells + display_width.visibleWidth(segments[kept]);
        }
        room = @as(usize, cols) -| meta_cells;
    }

    var out: std.Io.Writer = .fixed(buf);
    if (left_cells <= room) {
        out.writeAll(left_text) catch return out.buffered();
    } else if (room > 0) {
        const prefix = std.mem.trimEnd(u8, left_text[0..line_break.fit(left_text, room - 1).end], " \t\r\n");
        out.print("{s}…", .{prefix}) catch return out.buffered();
    }
    for (segments[0..kept]) |segment| {
        out.print("{s}{s}", .{ meta_separator, segment }) catch return out.buffered();
    }
    return out.buffered();
}

/// Byte offset of the separator that opens a status label's trailing meta
/// (`step k/n`, an `m:ss` clock, the interrupt hint); null without meta.
/// Segments are recognized by content, so a two-space gap inside the
/// activity (`Running  ls`) never reads as meta.
pub fn metaStart(label: []const u8) ?usize {
    var start: ?usize = null;
    var end = label.len;
    while (end > 0) {
        const segment_start = metaSegmentStart(label[0..end]) orelse break;
        if (segment_start < meta_separator.len) break;
        const sep = segment_start - meta_separator.len;
        if (!std.mem.eql(u8, label[sep..segment_start], meta_separator)) break;
        start = sep;
        end = sep;
    }
    return start;
}

/// Start of the trailing meta segment of `head`, or null when `head` does not
/// end with one. The interrupt hint and step prefix contain spaces, so they
/// are matched as whole suffixes before the space-free clock.
fn metaSegmentStart(head: []const u8) ?usize {
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        const hint = interruptHint(locale);
        if (std.mem.endsWith(u8, head, hint)) return head.len - hint.len;
    }
    const word_start = if (std.mem.findLast(u8, head, " ")) |space| space + 1 else 0;
    const word = head[word_start..];
    inline for (std.meta.tags(i18n.Locale)) |locale| {
        const prefix = i18n.output.text(locale, .activity_step_prefix);
        if (word_start >= prefix.len and isStepCount(word) and
            std.mem.eql(u8, head[word_start - prefix.len .. word_start], prefix)) return word_start - prefix.len;
    }
    if (isClock(word)) return word_start;
    return null;
}

fn isStepCount(word: []const u8) bool {
    const slash = std.mem.findScalar(u8, word, '/') orelse return false;
    return slash > 0 and slash + 1 < word.len and allDigits(word[0..slash]) and allDigits(word[slash + 1 ..]);
}

/// `m:ss` or `h:mm:ss`; a bare number in the activity is not a clock.
fn isClock(word: []const u8) bool {
    if (std.mem.findScalar(u8, word, ':') == null) return false;
    for (word) |byte| if (!std.ascii.isDigit(byte) and byte != ':') return false;
    return true;
}

fn allDigits(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// Copies display text without escape sequences or control bytes.
fn writeVisible(writer: *std.Io.Writer, text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(text, index), index + 1);
            continue;
        }
        try writer.writeByte(if (text[index] < 0x20 or text[index] == 0x7f) ' ' else text[index]);
        index += 1;
    }
}

/// `0:47`, `12:03`, `1:02:03`.
fn writeClock(writer: *std.Io.Writer, seconds: i64) !void {
    const total: u64 = @intCast(@max(seconds, 0));
    const secs = total % 60;
    const total_minutes = total / 60;
    if (total_minutes >= 60) {
        try writer.print("{d}:{d:0>2}:{d:0>2}", .{ total_minutes / 60, total_minutes % 60, secs });
    } else {
        try writer.print("{d}:{d:0>2}", .{ total_minutes, secs });
    }
}

/// The instant the turn clock reads. While reirin waits on user input the
/// clock is frozen at the moment the wait began, so time spent on an approval
/// or question never counts toward active work.
fn turnClockNow(stream: StreamState, now_ms: i64) i64 {
    if (stream.waiting_since_ms > 0 and stream.waiting_since_ms < now_ms) {
        return stream.waiting_since_ms;
    }
    return now_ms;
}

/// Origin of a running elapsed counter: the displayed seconds change on
/// whole-second boundaries after it. Null when no turn is timed or the clock
/// is frozen while waiting on user input.
pub fn activityClockOrigin(stream: StreamState, now_ms: i64) ?i64 {
    if (stream.turn_started_ms <= 0 or now_ms < stream.turn_started_ms) return null;
    if (stream.waiting_since_ms > 0) return null;
    return stream.turn_started_ms;
}

/// `  0:47`, the meta separator and the turn clock; nothing before the
/// turn is timed.
fn appendClock(writer: *std.Io.Writer, stream: StreamState, now_ms: i64) !void {
    if (stream.turn_started_ms <= 0 or now_ms < stream.turn_started_ms) return;
    try writer.writeAll(meta_separator);
    try writeClock(writer, @divTrunc(turnClockNow(stream, now_ms) - stream.turn_started_ms, std.time.ms_per_s));
}

/// Tracks whether reirin is waiting on user input (approval prompt or question)
/// and keeps the turn clock honest: the clock freezes when the wait
/// begins, and on resume the whole wait is excluded by shifting
/// turn_started_ms forward. Call whenever the waiting state may have changed.
pub fn syncWaitingClock(stream: *StreamState, waiting: bool, now_ms: i64) void {
    if (waiting) {
        if (stream.active and stream.waiting_since_ms == 0) {
            stream.waiting_since_ms = now_ms;
        }
        return;
    }
    if (stream.waiting_since_ms == 0) return;
    const waited = now_ms - stream.waiting_since_ms;
    if (waited > 0 and stream.turn_started_ms > 0) {
        stream.turn_started_ms += waited;
    }
    stream.waiting_since_ms = 0;
}

/// Width of the "• " marker every other activity row carries. While its
/// answer drains, a completed turn holds this blank marker column; timing and
/// usage belong to the transcript's closing rows, not the status area.
pub const completed_turn_label = "  ";

pub fn buildProgressLabel(buf: []u8, stream: StreamState, locale: i18n.Locale) ?[]const u8 {
    if (!stream.active) return null;
    return buildThinkingLabelFull(buf, stream, locale);
}

fn buildThinkingLabelFull(buf: []u8, stream: StreamState, locale: i18n.Locale) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(streamStatusVerb(stream, locale)) catch return streamStatusVerb(stream, locale);

    const parts = activityParts(stream);
    if (!hasActivityParts(&parts)) return out.buffered();

    out.writeAll(" | ") catch return out.buffered();

    var first = true;
    for (parts) |part| {
        if (part.count == 0) continue;
        writeActivityPart(&out, &first, part, locale) catch return out.buffered();
    }
    return out.buffered();
}

fn activityParts(stream: StreamState) [8]ActivityPart {
    return .{
        .{ .count = stream.read_count, .singular = .activity_read_one, .plural = .activity_read_many },
        .{ .count = stream.list_count, .singular = .activity_list_one, .plural = .activity_list_many },
        .{ .count = stream.write_count, .singular = .activity_write_one, .plural = .activity_write_many },
        .{ .count = stream.edit_count, .singular = .activity_edit_one, .plural = .activity_edit_many },
        .{ .count = stream.command_count, .singular = .activity_command_one, .plural = .activity_command_many },
        .{ .count = stream.subagents.count(), .singular = .activity_subagent_one, .plural = .activity_subagent_many },
        .{ .count = stream.open_count, .singular = .activity_open_one, .plural = .activity_open_many },
        .{ .count = stream.visual_count, .singular = .activity_visual_one, .plural = .activity_visual_many },
    };
}

fn hasActivityParts(parts: []const ActivityPart) bool {
    for (parts) |part| {
        if (part.count > 0) return true;
    }
    return false;
}

fn writeActivityPart(writer: *std.Io.Writer, first: *bool, part: ActivityPart, locale: i18n.Locale) !void {
    if (!first.*) try writer.writeAll(", ");
    first.* = false;
    switch (if (part.count == 1) part.singular else part.plural) {
        inline .activity_read_one,
        .activity_read_many,
        .activity_list_one,
        .activity_list_many,
        .activity_write_one,
        .activity_write_many,
        .activity_edit_one,
        .activity_edit_many,
        .activity_command_one,
        .activity_command_many,
        .activity_subagent_one,
        .activity_subagent_many,
        .activity_open_one,
        .activity_open_many,
        .activity_visual_one,
        .activity_visual_many,
        => |message| try i18n.output.format(writer, locale, message, .{part.count}),
        else => unreachable,
    }
}

pub fn formatTokenCountCompact(buf: []u8, tokens: u64) []const u8 {
    if (tokens < 1000) return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch "0";

    const whole = tokens / 1000;
    const tenths = (tokens % 1000) / 100;
    if (whole < 10 and tenths > 0) {
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ whole, tenths }) catch "1k";
    }
    return std.fmt.bufPrint(buf, "{d}k", .{whole}) catch "1k";
}

/// Compact turn duration for usage rows: `7s`, `2m 10s`, `1h 00m`.
pub fn formatTurnDuration(buf: []u8, duration_ms: u64) []const u8 {
    const total_seconds = duration_ms / std.time.ms_per_s;
    if (total_seconds < 60) {
        return std.fmt.bufPrint(buf, "{d}s", .{total_seconds}) catch "0s";
    }
    if (total_seconds < 60 * 60) {
        const minutes = total_seconds / 60;
        const seconds = total_seconds % 60;
        return std.fmt.bufPrint(buf, "{d}m {d}s", .{ minutes, seconds }) catch "1m 0s";
    }
    const hours = total_seconds / (60 * 60);
    const minutes = (total_seconds % (60 * 60)) / 60;
    return std.fmt.bufPrint(buf, "{d}h {d:0>2}m", .{ hours, minutes }) catch "1h 00m";
}

/// Turn usage as independent atomic values in priority order: output, the
/// message estimate, cache read, cache write. Width-aware presenters drop
/// whole values from the end; none is ever split. Empty before the first
/// usage report. Self-contained, so copying keeps every segment valid.
///
/// The input figure is the estimate of the user's own message, not the
/// provider's prompt tokens (which include the whole context), so it is
/// labelled as such: `412 tokens out  ~5 from you`. Provider-reported
/// cache counts follow (`640 cache read  80 cache write`); an unreported
/// count is omitted, while a reported zero is shown.
pub const TokenProgressSegments = struct {
    buf: [384]u8 = undefined,
    starts: [4]usize = undefined,
    ends: [4]usize = undefined,
    len: usize = 0,

    pub fn init(progress: types.TurnTokenProgress, locale: i18n.Locale) std.Io.Writer.Error!TokenProgressSegments {
        var self: TokenProgressSegments = .{};
        if (progress.input_tokens == 0 and progress.output_tokens == 0 and
            progress.cache_read_tokens == null and progress.cache_write_tokens == null) return self;
        var writer: std.Io.Writer = .fixed(&self.buf);
        var count_buf: [24]u8 = undefined;
        var start = writer.end;
        try i18n.output.format(&writer, locale, .activity_output_tokens, .{formatTokenCountCompact(&count_buf, progress.output_tokens)});
        self.push(start, writer.end);
        if (progress.input_tokens > 0) {
            start = writer.end;
            try i18n.output.format(&writer, locale, .activity_input_tokens, .{
                if (progress.input_exact) "" else "~",
                formatTokenCountCompact(&count_buf, progress.input_tokens),
            });
            self.push(start, writer.end);
        }
        if (progress.cache_read_tokens) |tokens| {
            start = writer.end;
            try i18n.output.format(&writer, locale, .activity_cache_read_tokens, .{formatTokenCountCompact(&count_buf, tokens)});
            self.push(start, writer.end);
        }
        if (progress.cache_write_tokens) |tokens| {
            start = writer.end;
            try i18n.output.format(&writer, locale, .activity_cache_write_tokens, .{formatTokenCountCompact(&count_buf, tokens)});
            self.push(start, writer.end);
        }
        return self;
    }

    pub fn get(self: *const TokenProgressSegments, index: usize) []const u8 {
        return self.buf[self.starts[index]..self.ends[index]];
    }

    /// Localized messages carry their own leading separator; the segment
    /// itself is only the value and its unit.
    fn push(self: *TokenProgressSegments, start: usize, end: usize) void {
        var value_start = start;
        while (value_start < end and self.buf[value_start] == ' ') value_start += 1;
        self.starts[self.len] = value_start;
        self.ends[self.len] = end;
        self.len += 1;
    }
};

/// `  322 tokens out  ~19 from you`; nothing before the first usage report.
pub fn appendTokenProgressSuffix(writer: *std.Io.Writer, progress: types.TurnTokenProgress, locale: i18n.Locale) !void {
    const segments = try TokenProgressSegments.init(progress, locale);
    for (0..segments.len) |index| {
        try writer.writeAll(meta_separator);
        try writer.writeAll(segments.get(index));
    }
}

test "turn status keeps the call, step, clock, and hint adjacent and drops the hint then the clock when narrow" {
    var buf: [256]u8 = undefined;
    const stream: StreamState = .{ .active = true, .phase = .running, .turn_started_ms = 1_000 };
    const status: TurnStatus = .{
        .activity = .{ .call = .{ .tool = "shell", .target = "python -m pytest \x1b[2mtest_calc.py\x1b[0m" } },
        .step = .{ .index = 2, .total = 5 },
        .interrupt_hint = true,
    };
    const wide = buildTurnStatusLabel(&buf, stream, status, 48_000, 120).?;
    try std.testing.expectEqualStrings("• Running  python -m pytest test_calc.py  step 2/5  0:47  esc esc to interrupt", wide);
    try std.testing.expectEqual(@as(?usize, "• Running  python -m pytest test_calc.py".len), metaStart(wide));

    // The hint drops first.
    const medium = buildTurnStatusLabel(&buf, stream, status, 48_000, 60).?;
    try std.testing.expectEqualStrings("• Running  python -m pytest test_calc.py  step 2/5  0:47", medium);

    // Then the clock; the activity clips last.
    const narrow = buildTurnStatusLabel(&buf, stream, status, 48_000, 36).?;
    try std.testing.expectEqualStrings("• Running  python -m…  step 2/5", narrow);
    try std.testing.expect(display_width.visibleWidth(narrow) <= 36);

    const tiny = buildTurnStatusLabel(&buf, stream, status, 48_000, 20).?;
    try std.testing.expectEqualStrings("• Running  python…", tiny);
    try std.testing.expect(display_width.visibleWidth(tiny) <= 20);

    const read = buildTurnStatusLabel(&buf, stream, .{ .activity = .{ .call = .{ .tool = "read", .target = "calc.py" } } }, 1_000, 0).?;
    try std.testing.expectEqualStrings("• Running  read calc.py  0:00", read);
    const writing = buildTurnStatusLabel(&buf, stream, .{ .activity = .writing_code, .step = .{ .index = 1, .total = 3 } }, 0, 0).?;
    try std.testing.expectEqualStrings("• Writing code  step 1/3", writing);
    // A running tool's own phrase is the activity; its verb is not repeated.
    const tool = buildTurnStatusLabel(&buf, stream, .{ .activity = .{ .tool = "Running sleep 4; echo first" }, .interrupt_hint = true }, 2_000, 120).?;
    try std.testing.expectEqualStrings("• Running sleep 4; echo first  0:01  esc esc to interrupt", tool);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tool, "Running"));
    const waiting = buildTurnStatusLabel(&buf, stream, .{ .activity = .waiting_for_agents }, 2_000, 0).?;
    try std.testing.expectEqualStrings("• Waiting for agents  0:01", waiting);
    // Two-space gaps inside the activity are not meta.
    try std.testing.expect(metaStart("• Running  ls  -la") == null);
    try std.testing.expect(metaStart("• Running  sleep 10") == null);
    try std.testing.expectEqual(@as(?usize, "• Running  sleep 10".len), metaStart("• Running  sleep 10  0:03"));
}

test "turn clock freezes while waiting on user input, excludes the wait, and accumulates repeated prompts" {
    var stream: StreamState = .{ .active = true, .turn_started_ms = 1_000 };
    var buf: [64]u8 = undefined;

    syncWaitingClock(&stream, true, 5_000);
    try std.testing.expectEqual(@as(i64, 5_000), stream.waiting_since_ms);

    try std.testing.expectEqualStrings("• Thinking  0:04", buildTurnLabel(&buf, stream, 900_000, .en).?);
    try std.testing.expectEqual(@as(?i64, null), activityClockOrigin(stream, 900_000));

    syncWaitingClock(&stream, false, 900_000);
    try std.testing.expectEqual(@as(i64, 0), stream.waiting_since_ms);
    try std.testing.expectEqualStrings("• Thinking  0:04", buildTurnLabel(&buf, stream, 900_000, .en).?);
    try std.testing.expectEqualStrings("• Thinking  0:07", buildTurnLabel(&buf, stream, 903_000, .en).?);

    // Every wait is excluded, however many prompts one turn raises.
    stream = .{ .active = true, .turn_started_ms = 1_000 };
    syncWaitingClock(&stream, true, 2_000);
    syncWaitingClock(&stream, false, 10_000);
    syncWaitingClock(&stream, true, 11_000);
    syncWaitingClock(&stream, false, 20_000);
    try std.testing.expectEqualStrings("• Thinking  0:02", buildTurnLabel(&buf, stream, 20_000, .en).?);

    // A turn without a recorded start has no clock to shift.
    stream = .{ .active = true, .turn_started_ms = 0 };
    syncWaitingClock(&stream, true, 1_000);
    syncWaitingClock(&stream, false, 9_000);
    try std.testing.expectEqual(@as(i64, 0), stream.turn_started_ms);
    try std.testing.expectEqual(@as(i64, 0), stream.waiting_since_ms);
}

test "i18n activity labels retain metadata and fit narrow cells" {
    var buf: [512]u8 = undefined;
    const stream: StreamState = .{ .active = true, .turn_started_ms = 1_000 };
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const status: TurnStatus = .{ .locale = locale, .step = .{ .index = 2, .total = 5 }, .interrupt_hint = true };
        const wide = buildTurnStatusLabel(&buf, stream, status, 48_000, 120).?;
        try std.testing.expect(std.mem.find(u8, wide, interruptHint(locale)) != null);
        try std.testing.expect(metaStart(wide) != null);
        for ([_]u16{ 1, 8, 16, 24, 40 }) |cols| {
            const narrow = buildTurnStatusLabel(&buf, stream, status, 48_000, cols).?;
            try std.testing.expect(std.unicode.utf8ValidateSlice(narrow));
            try std.testing.expect(display_width.visibleWidth(narrow) <= cols);
        }
    }
}

test "metadata activity drops every optional segment at its protected boundary" {
    var buf: [512]u8 = undefined;
    const stream: StreamState = .{ .active = true, .phase = .running, .turn_started_ms = 1_000 };
    const status: TurnStatus = .{ .activity = .{ .call = .{ .tool = "shell", .target = "a-very-long-command-name-without-spaces" } }, .step = .{ .index = 2, .total = 5 }, .interrupt_hint = true };
    const step_cells = display_width.visibleWidth("  step 2/5");
    const clock_cells = display_width.visibleWidth("  0:11");
    const hint_cells = display_width.visibleWidth(meta_separator) + display_width.visibleWidth(interruptHint(.en));
    // The hint yields before the activity loses a cell; the clock and step
    // yield only to its protected width.
    const activity_cells = display_width.visibleWidth("• Running  a-very-long-command-name-without-spaces");
    const boundaries = [_]struct { width: usize, present: []const u8 }{
        .{ .width = activity_cells + step_cells + clock_cells + hint_cells, .present = "esc esc to interrupt" },
        .{ .width = protected_activity_cells + step_cells + clock_cells, .present = "0:11" },
        .{ .width = protected_activity_cells + step_cells, .present = "step 2/5" },
    };
    for (boundaries) |boundary| {
        const fits = buildTurnStatusLabel(&buf, stream, status, 12_000, @intCast(boundary.width)).?;
        try std.testing.expect(std.mem.endsWith(u8, fits, boundary.present));
        const drops = buildTurnStatusLabel(&buf, stream, status, 12_000, @intCast(boundary.width - 1)).?;
        try std.testing.expect(std.mem.find(u8, drops, boundary.present) == null);
        try std.testing.expect(display_width.visibleWidth(drops) <= boundary.width - 1);
    }
}

test "turn usage keeps every value atomic and its unit beside its number in each locale" {
    const progress: types.TurnTokenProgress = .{ .output_tokens = 50, .input_tokens = 14, .input_exact = false, .cache_read_tokens = 640, .cache_write_tokens = 80 };
    const expected = [_]struct { locale: i18n.Locale, values: [4][]const u8 }{
        .{ .locale = .en, .values = .{ "50 tokens out", "~14 from you", "640 cache read", "80 cache write" } },
        .{ .locale = .zh, .values = .{ "输出 50 token", "你输入 ~14", "缓存读取 640", "缓存写入 80" } },
        .{ .locale = .ja, .values = .{ "出力 50 トークン", "あなたの入力 ~14", "キャッシュ読取 640", "キャッシュ書込 80" } },
    };
    for (expected) |case| {
        const segments = try TokenProgressSegments.init(progress, case.locale);
        try std.testing.expectEqual(@as(usize, 4), segments.len);
        for (case.values, 0..) |value, index| try std.testing.expectEqualStrings(value, segments.get(index));
    }
}
