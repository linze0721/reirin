const std = @import("std");
const worker_runtime = @import("../agent/worker_runtime.zig");
const display_width = @import("../shared/display_width.zig");
const io_mod = @import("../shared/io.zig");
const progress_graph = @import("../progress/progress_graph.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const ui_wake = @import("../shared/ui_wake.zig");

/// Mirrors child activity into the parent's live progress graph under the
/// parent-visible subagent call id.
pub const GraphFeed = struct {
    service: *progress_graph.Service,
    parent_call_id_buf: [128]u8 = undefined,
    parent_call_id_len: u8 = 0,

    pub fn init(service: *progress_graph.Service, parent_call_id: []const u8) ?GraphFeed {
        var feed: GraphFeed = .{ .service = service };
        if (parent_call_id.len == 0 or parent_call_id.len > feed.parent_call_id_buf.len) return null;
        @memcpy(feed.parent_call_id_buf[0..parent_call_id.len], parent_call_id);
        feed.parent_call_id_len = @intCast(parent_call_id.len);
        return feed;
    }

    fn parentCallId(self: *const GraphFeed) []const u8 {
        return self.parent_call_id_buf[0..self.parent_call_id_len];
    }
};

pub const max_live_calls = 64;

/// One child tool call as last observed. Holds only the tool name and a masked
/// one-line activity summary, never arguments or results.
pub const LiveCall = struct {
    id_buf: [64]u8 = undefined,
    id_len: u8 = 0,
    name_buf: [48]u8 = undefined,
    name_len: u8 = 0,
    summary_buf: [160]u8 = undefined,
    summary_len: u8 = 0,
    state: enum { running, completed, failed } = .running,

    pub fn id(self: *const LiveCall) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn name(self: *const LiveCall) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn summary(self: *const LiveCall) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }

    fn setSummary(self: *LiveCall, text: []const u8) void {
        self.summary_len = @intCast(writeActivity(&self.summary_buf, text));
    }
};

pub const CallsView = struct {
    /// Number of calls copied into the caller's buffer.
    count: usize,
    /// Increases on every recorded call change.
    generation: u64,
};

pub const LiveMetrics = struct {
    input_tokens: std.atomic.Value(u64) = .init(0),
    /// Input plus output tokens of every model request this work made.
    work_tokens: std.atomic.Value(u64) = .init(0),
    mutex: std.Io.Mutex = .init,
    progress: types.SubagentProgress = .{},
    cost_usd: ?f64 = null,
    cost_baseline: f64 = 0,
    /// Rendered answer text since the last sentence boundary, plain and
    /// one line; display-only, dropped with the metrics.
    answer_tail: [answer_tail_capacity]u8 = undefined,
    answer_tail_len: usize = 0,
    /// Set before the child thread starts; never changed while it runs.
    graph: ?GraphFeed = null,
    /// Optional status observer (e.g. parent SessionHost maintenance wake).
    /// Set before live metrics start publishing; never changed while running.
    status_observer: ?StatusObserver = null,
    /// Ring of child tool calls in start order; the oldest is dropped when full.
    calls: [max_live_calls]LiveCall = undefined,
    calls_start: usize = 0,
    calls_len: usize = 0,
    call_generation: u64 = 0,

    pub const StatusObserver = struct {
        ctx: *anyopaque,
        notify_fn: *const fn (*anyopaque) void,
    };

    fn notifyChanged(self: *const LiveMetrics) void {
        if (self.status_observer) |observer| {
            observer.notify_fn(observer.ctx);
        } else {
            ui_wake.notify();
        }
    }

    pub fn snapshot(self: *LiveMetrics) Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return .{
            .input_tokens = self.input_tokens.load(.monotonic),
            .work_tokens = self.work_tokens.load(.monotonic),
            .progress = self.progress,
            .cost_usd = self.cost_usd,
        };
    }

    pub fn addWorkTokens(self: *LiveMetrics, tokens: u64) void {
        _ = self.work_tokens.fetchAdd(tokens, .monotonic);
        self.notifyChanged();
    }

    pub fn setCost(self: *LiveMetrics, cost: ?f64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.cost_usd = if (cost) |value| @max(value - self.cost_baseline, 0) else null;
        self.mutex.unlock(io_mod.getIo());
        self.notifyChanged();
    }

    /// Feeds rendered answer text and returns the latest sentence it now
    /// shows, in `out`, for the caller to mask and `setOutput`. Empty when
    /// the text added nothing printable. Callers pass only rendered answer
    /// text, never reasoning or notices.
    pub fn appendAnswerText(self: *LiveMetrics, text: []const u8, out: *[answer_tail_capacity]u8) []const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var plain_buf: [answer_tail_capacity]u8 = undefined;
        const plain = plainLine(&plain_buf, text);
        if (plain.len == 0) return "";
        var joined_buf: [answer_tail_capacity * 2]u8 = undefined;
        const tail = self.answer_tail[0..self.answer_tail_len];
        const joined = std.fmt.bufPrint(&joined_buf, "{s}{s}", .{ tail, plain }) catch unreachable;
        const sentence = lastSentence(joined);
        // Keep only the open sentence (bounded) for the next delta.
        const keep = utf8Suffix(joined[sentenceStart(joined)..], self.answer_tail.len);
        std.mem.copyForwards(u8, self.answer_tail[0..keep.len], keep);
        self.answer_tail_len = keep.len;
        const bounded = utf8Prefix(sentence, out.len);
        @memcpy(out[0..bounded.len], bounded);
        return out[0..bounded.len];
    }

    /// Stores the masked latest sentence, cut at a UTF-8 boundary.
    pub fn setOutput(self: *LiveMetrics, sentence: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const bounded = utf8Prefix(std.mem.trim(u8, sentence, " "), self.progress.output_buf.len);
        @memcpy(self.progress.output_buf[0..bounded.len], bounded);
        @memset(self.progress.output_buf[bounded.len..], 0);
        self.progress.output_len = @intCast(bounded.len);
        self.mutex.unlock(io_mod.getIo());
        self.notifyChanged();
    }

    /// A restarted answer starts over.
    pub fn clearOutput(self: *LiveMetrics) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.answer_tail_len = 0;
        self.progress.output_buf = @splat(0);
        self.progress.output_len = 0;
    }

    pub fn setPhase(self: *LiveMetrics, phase: @FieldType(types.SubagentProgress, "phase")) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.progress.phase = phase;
        if (phase == .thinking or phase == .generating) setActivity(&self.progress, "");
        const progress = self.progress;
        self.mutex.unlock(io_mod.getIo());
        self.publishPhase(progress);
        self.notifyChanged();
    }

    /// Borrows event text only during this call. Retains only tool names and masked
    /// one-line activity summaries per call, never tool arguments, results, or assistant text.
    pub fn appendEvent(self: *LiveMetrics, event: worker_runtime.WorkerEvent) void {
        defer self.notifyChanged();
        switch (event) {
            .turn_phase_update => |update| self.setPhase(switch (update.phase) {
                .thinking => .thinking,
                .generating => .generating,
                .running, .waiting_for_subagent => .running,
            }),
            .tool_lifecycle => |lifecycle| {
                self.mutex.lockUncancelable(io_mod.getIo());
                switch (lifecycle) {
                    .provisional => {},
                    .authoritative_started => |started| {
                        self.progress.phase = .running;
                        self.startCall(started.id.call_id, started.tool_name);
                    },
                    .progress => |update| {
                        setActivity(&self.progress, update.text);
                        if (self.findCall(update.id.call_id)) |call| {
                            call.setSummary(update.text);
                            self.call_generation += 1;
                        }
                    },
                    .terminal => |terminal| {
                        setActivity(&self.progress, terminal.outcome.summary);
                        if (terminal.outcome.kind != .deferred) self.progress.finished_tools += 1;
                        const failed = terminal.outcome.kind == .failed or
                            (terminal.outcome.kind == .completed and commandFailed(terminal.result_memory));
                        if (failed) self.progress.failed_tools += 1;
                        if (self.findCall(terminal.id.call_id)) |call| {
                            call.setSummary(terminal.outcome.summary);
                            call.state = switch (terminal.outcome.kind) {
                                .completed => if (failed) .failed else .completed,
                                .failed, .denied, .cancelled => .failed,
                                .deferred => call.state,
                            };
                            self.call_generation += 1;
                        }
                    },
                    .turn_finished => self.progress.phase = .finished,
                }
                const progress = self.progress;
                self.mutex.unlock(io_mod.getIo());
                if (lifecycle != .provisional) self.publishPhase(progress);
            },
            else => {},
        }
    }

    /// Copies the newest min(out.len, recorded) calls into `out` in start order.
    pub fn copyCalls(self: *LiveMetrics, out: []LiveCall) CallsView {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const count = @min(out.len, self.calls_len);
        const skip = self.calls_len - count;
        for (out[0..count], 0..) |*slot, index| {
            slot.* = self.calls[(self.calls_start + skip + index) % max_live_calls];
        }
        return .{ .count = count, .generation = self.call_generation };
    }

    /// Ids longer than `LiveCall.id_buf` are skipped rather than truncated so two
    /// distinct calls can never merge into one row.
    fn startCall(self: *LiveMetrics, call_id: []const u8, tool_name: []const u8) void {
        if (call_id.len == 0 or call_id.len > @sizeOf(@FieldType(LiveCall, "id_buf"))) return;
        const call = self.findCall(call_id) orelse blk: {
            if (self.calls_len == max_live_calls) {
                self.calls_start = (self.calls_start + 1) % max_live_calls;
                self.calls_len -= 1;
            }
            const slot = &self.calls[(self.calls_start + self.calls_len) % max_live_calls];
            self.calls_len += 1;
            slot.* = .{};
            @memcpy(slot.id_buf[0..call_id.len], call_id);
            slot.id_len = @intCast(call_id.len);
            break :blk slot;
        };
        call.name_len = @intCast(writeActivity(&call.name_buf, tool_name));
        call.setSummary("");
        call.state = .running;
        self.call_generation += 1;
    }

    /// Searches newest first so a reused id resolves to its latest call.
    fn findCall(self: *LiveMetrics, call_id: []const u8) ?*LiveCall {
        var index = self.calls_len;
        while (index > 0) {
            index -= 1;
            const call = &self.calls[(self.calls_start + index) % max_live_calls];
            if (std.mem.eql(u8, call.id(), call_id)) return call;
        }
        return null;
    }

    fn publishPhase(self: *LiveMetrics, progress: types.SubagentProgress) void {
        const feed = if (self.graph) |*value| value else return;
        feed.service.submit(.{ .subagent_phase = .{
            .parent_call_id = feed.parentCallId(),
            .phase = progress.phase,
            .at_ms = io_mod.milliTimestamp(),
        } });
    }
};

pub const Snapshot = struct {
    input_tokens: u64 = 0,
    work_tokens: u64 = 0,
    cost_usd: ?f64 = null,
    progress: types.SubagentProgress = .{},
};

/// Bytes of open answer text kept to find the next sentence boundary.
pub const answer_tail_capacity = 480;

/// The rendered text as one plain line: escapes dropped, line breaks and
/// whitespace folded to single spaces, unsafe runes removed.
fn plainLine(buf: []u8, text: []const u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    var pending_space = false;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = ansiEnd(text, index);
            continue;
        }
        const rune = display_width.decodeNextRune(text, index);
        const bytes = text[index .. index + rune.len];
        index += rune.len;
        if (rune.codepoint == '\n' or rune.codepoint == '\r' or rune.codepoint == '\t' or rune.codepoint == ' ') {
            pending_space = true;
            continue;
        }
        if (!text_utils.isTerminalSafe(bytes)) continue;
        const space: usize = @intFromBool(pending_space);
        if (len + space + bytes.len > buf.len) break;
        if (pending_space) buf[len] = ' ';
        len += space;
        pending_space = false;
        @memcpy(buf[len..][0..bytes.len], bytes);
        len += bytes.len;
    }
    // A trailing break still separates this delta from the next one.
    if (pending_space and len < buf.len) {
        buf[len] = ' ';
        len += 1;
    }
    return buf[0..len];
}

fn isSentenceEnd(codepoint: u21) bool {
    return switch (codepoint) {
        '.', '!', '?', '。', '！', '？', '…' => true,
        else => false,
    };
}

/// Byte index where the open (unterminated) sentence of `text` starts.
fn sentenceStart(text: []const u8) usize {
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const rune = display_width.decodeNextRune(text, index);
        index += rune.len;
        if (isSentenceEnd(rune.codepoint)) start = index;
    }
    return start;
}

/// The sentence still being written, else the last finished one.
fn lastSentence(text: []const u8) []const u8 {
    const open = std.mem.trim(u8, text[sentenceStart(text)..], " ");
    if (open.len > 0) return open;
    const finished = std.mem.trimEnd(u8, text, " ");
    return std.mem.trim(u8, finished[sentenceStart(finished[0..lastRuneStart(finished)])..], " ");
}

fn lastRuneStart(text: []const u8) usize {
    var index = text.len;
    while (index > 0) {
        index -= 1;
        if ((text[index] & 0xc0) != 0x80) return index;
    }
    return 0;
}

fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var len = max;
    while (len > 0 and (text[len] & 0xc0) == 0x80) len -= 1;
    return text[0..len];
}

fn utf8Suffix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var start = text.len - max;
    while (start < text.len and (text[start] & 0xc0) == 0x80) start += 1;
    return text[start..];
}

fn commandFailed(memory: ?types.ToolResultMemory) bool {
    const presentation = (memory orelse return false).command_process_presentation orelse return false;
    return switch (presentation) {
        .exit_code => |code| code != 0,
        .signal, .timed_out, .output_capture_failed => true,
    };
}

/// TurnContext masks lifecycle labels before this boundary. Keep their first line
/// without terminal styling or markers; this is latest activity, not a tool selection.
fn setActivity(progress: *types.SubagentProgress, text: []const u8) void {
    progress.activity_len = @intCast(writeActivity(&progress.activity_buf, text));
}

/// Writes the sanitized first line of `text` into `buf`, zero-filling the rest,
/// and returns the written length.
fn writeActivity(buf: []u8, text: []const u8) usize {
    const line_end = @min(
        std.mem.findScalar(u8, text, '\n') orelse text.len,
        std.mem.findScalar(u8, text, '\r') orelse text.len,
    );
    const line = text[0..line_end];
    var index: usize = 0;
    var len: usize = 0;
    var stripped_marker = false;
    while (index < line.len) {
        if (line[index] == 0x1b) {
            index = ansiEnd(line, index);
            continue;
        }
        const rune = display_width.decodeNextRune(line, index);
        const bytes = line[index .. index + rune.len];
        index += rune.len;
        if (!text_utils.isTerminalSafe(bytes)) continue;
        if (len == 0) {
            if (std.mem.eql(u8, bytes, " ")) continue;
            if (!stripped_marker and (rune.codepoint == '●' or rune.codepoint == '■' or
                rune.codepoint == '⊘' or rune.codepoint == '↻'))
            {
                stripped_marker = true;
                continue;
            }
        }
        if (len + bytes.len > buf.len) break;
        @memcpy(buf[len..][0..bytes.len], bytes);
        len += bytes.len;
    }
    while (len > 0 and buf[len - 1] == ' ') len -= 1;
    @memset(buf[len..], 0);
    return len;
}

fn ansiEnd(text: []const u8, index: usize) usize {
    if (index + 1 >= text.len) return text.len;
    switch (text[index + 1]) {
        // The shared helper handles CSI and OSC, including both OSC terminators.
        '[', ']' => return display_width.ansiSequenceEnd(text, index),
        'P', 'X', '^', '_' => {
            var end = index + 2;
            while (end + 1 < text.len) : (end += 1) {
                if (text[end] == 0x1b and text[end + 1] == '\\') return end + 2;
            }
            return text.len;
        },
        else => {
            var end = index + 1;
            while (end < text.len and text[end] >= 0x20 and text[end] <= 0x2f) : (end += 1) {}
            return @min(end + 1, text.len);
        },
    }
}

const test_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call" };

fn expectedProgress(
    phase: @FieldType(types.SubagentProgress, "phase"),
    finished: u64,
    failed: u64,
    activity: []const u8,
) types.SubagentProgress {
    var progress = types.SubagentProgress{ .phase = phase, .finished_tools = finished, .failed_tools = failed };
    @memcpy(progress.activity_buf[0..activity.len], activity);
    progress.activity_len = @intCast(activity.len);
    return progress;
}

test "child live metrics exact snapshots preserve atomic tokens and copy activity" {
    var metrics: LiveMetrics = .{};
    try std.testing.expectEqualDeep(Snapshot{}, metrics.snapshot());
    metrics.input_tokens.store(123, .monotonic);
    metrics.appendEvent(.{ .tool_lifecycle = .{ .provisional = .{
        .id = test_id,
        .tool_name = "read_file",
        .activity_kind = .read,
    } } });
    try std.testing.expectEqualDeep(Snapshot{ .input_tokens = 123 }, metrics.snapshot());
    metrics.appendEvent(.{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = test_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "do not display arguments",
    } } });
    var text = "● Reading file".*;
    metrics.appendEvent(.{ .tool_lifecycle = .{ .progress = .{ .id = test_id, .text = &text } } });
    @memset(&text, 'x');
    const snapshot = metrics.snapshot();
    try std.testing.expectEqualDeep(Snapshot{
        .input_tokens = 123,
        .progress = expectedProgress(.running, 0, 0, "Reading file"),
    }, snapshot);
    metrics.appendEvent(.{ .tool_lifecycle = .{ .terminal = .{
        .id = test_id,
        .outcome = .{ .kind = .completed, .summary = "■ Read file" },
        .result = "private result body",
    } } });
    try std.testing.expectEqualDeep(Snapshot{
        .input_tokens = 123,
        .progress = expectedProgress(.running, 1, 0, "Read file"),
    }, metrics.snapshot());
    try std.testing.expectEqualStrings("Reading file", snapshot.progress.activity());
}

test "child live metrics activity sanitizes controls and truncates at UTF8 boundaries" {
    const cases = [_]struct { text: []const u8, expected: []const u8 }{
        .{ .text = "\x1b[31m●\x1b[0m Reading \x1b]8;;file:///tmp/a\x07文件\x1b]8;;\x1b\\  \nsecret second line", .expected = "Reading 文件" },
        .{ .text = "■ Read\rrewritten line", .expected = "Read" },
        .{ .text = "⊘ Denied\t\x00\x7f\xc2\x85\xe2\x80\xae file", .expected = "Denied file" },
        .{ .text = "↻ Deferred file", .expected = "Deferred file" },
        .{ .text = "Keep ● interior marker", .expected = "Keep ● interior marker" },
        .{ .text = "● ● Keep second marker", .expected = "● Keep second marker" },
        .{ .text = "Read\x1b]unterminated hidden", .expected = "Read" },
        .{ .text = "Read\x1b[", .expected = "Read" },
        .{ .text = "\x1b(0Read\x1b(B\x1bPprivate\x1b\\\x1b_private\x1b\\ file", .expected = "Read file" },
        .{ .text = "Read\x1b^hidden", .expected = "Read" },
        .{ .text = "Read\xff\xc0\x80 file", .expected = "Read file" },
        .{ .text = "\nnot first line", .expected = "" },
        .{ .text = "a" ** 161, .expected = "a" ** 160 },
        .{ .text = "● " ++ "a" ** 159 ++ "é", .expected = "a" ** 159 },
        .{ .text = "● " ++ "a" ** 158 ++ "éx", .expected = "a" ** 158 ++ "é" },
        .{ .text = "界" ** 54, .expected = "界" ** 53 },
    };
    for (cases) |case| {
        var metrics: LiveMetrics = .{};
        metrics.appendEvent(.{ .tool_lifecycle = .{ .progress = .{ .id = test_id, .text = case.text } } });
        const snapshot = metrics.snapshot();
        try std.testing.expectEqualDeep(Snapshot{ .progress = expectedProgress(.thinking, 0, 0, case.expected) }, snapshot);
        try std.testing.expect(text_utils.isTerminalSafe(snapshot.progress.activity()));
        try std.testing.expect(std.unicode.utf8ValidateSlice(snapshot.progress.activity()));
    }
}

test "child live calls record ordered masked summaries without results or arguments" {
    var metrics: LiveMetrics = .{};
    var out: [max_live_calls]LiveCall = undefined;
    try std.testing.expectEqual(CallsView{ .count = 0, .generation = 0 }, metrics.copyCalls(&out));
    const first: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call-a" };
    const second: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call-b" };
    for ([_]types.ToolLifecycleId{ first, second }, [_][]const u8{ "read_file", "run_command" }) |id, tool| {
        metrics.appendEvent(.{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = tool,
            .activity_kind = .read,
            .arguments_json = "{\"secret\":\"argument payload\"}",
        } } });
    }
    metrics.appendEvent(.{ .tool_lifecycle = .{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "call-c" }, .tool_name = "edit", .activity_kind = .read } } });
    var view = metrics.copyCalls(&out);
    try std.testing.expectEqual(@as(usize, 2), view.count);
    var generation = view.generation;
    metrics.appendEvent(.{ .tool_lifecycle = .{ .progress = .{ .id = first, .text = "\x1b[1m● Reading\x1b[0m a.zig\nsecond line" } } });
    metrics.appendEvent(.{ .tool_lifecycle = .{ .terminal = .{
        .id = second,
        .outcome = .{ .kind = .completed, .summary = "■ Ran tests" },
        .result = "private result body",
        .result_memory = .{ .command_process_presentation = .{ .exit_code = 1 } },
    } } });
    view = metrics.copyCalls(&out);
    try std.testing.expect(view.generation > generation);
    generation = view.generation;
    try std.testing.expectEqual(@as(usize, 2), view.count);
    try std.testing.expectEqualStrings("call-a", out[0].id());
    try std.testing.expectEqualStrings("read_file", out[0].name());
    try std.testing.expectEqualStrings("Reading a.zig", out[0].summary());
    try std.testing.expectEqual(.running, out[0].state);
    try std.testing.expectEqualStrings("call-b", out[1].id());
    try std.testing.expectEqualStrings("Ran tests", out[1].summary());
    try std.testing.expectEqual(.failed, out[1].state);
    metrics.appendEvent(.{ .tool_lifecycle = .{ .terminal = .{
        .id = first,
        .outcome = .{ .kind = .completed, .summary = "Read a.zig" },
        .result = "private result body",
    } } });
    view = metrics.copyCalls(&out);
    try std.testing.expect(view.generation > generation);
    try std.testing.expectEqual(.completed, out[0].state);
    for (out[0..view.count]) |*call| {
        for ([_][]const u8{ call.id(), call.name(), call.summary() }) |text| {
            try std.testing.expect(std.mem.find(u8, text, "private") == null);
            try std.testing.expect(std.mem.find(u8, text, "argument") == null);
            try std.testing.expect(text_utils.isTerminalSafe(text));
        }
    }
    var one: [1]LiveCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), metrics.copyCalls(&one).count);
    try std.testing.expectEqualStrings("call-b", one[0].id());

    var id_buf: [16]u8 = undefined;
    for (0..max_live_calls + 3) |index| {
        const call_id = try std.fmt.bufPrint(&id_buf, "ring-{d}", .{index});
        metrics.appendEvent(.{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 2, .call_id = call_id },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
            .arguments_json = "{}",
        } } });
    }
    view = metrics.copyCalls(&out);
    try std.testing.expectEqual(@as(usize, max_live_calls), view.count);
    try std.testing.expectEqualStrings("ring-3", out[0].id());
    try std.testing.expectEqualStrings("ring-66", out[max_live_calls - 1].id());
    metrics.appendEvent(.{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 2, .call_id = "x" ** 65 },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{}",
    } } });
    try std.testing.expectEqual(view, metrics.copyCalls(&out));
}

test "live metrics notifies attached status observer across metric updates" {
    const Probe = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn notify(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
    };
    var probe: Probe = .{};
    var metrics: LiveMetrics = .{
        .status_observer = .{ .ctx = &probe, .notify_fn = Probe.notify },
    };
    metrics.addWorkTokens(12);
    metrics.setCost(0.05);
    metrics.setOutput("ready");
    metrics.setPhase(.running);
    metrics.appendEvent(.{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call-wake" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{}",
    } } });
    try std.testing.expectEqual(@as(usize, 5), probe.count.load(.acquire));
}
