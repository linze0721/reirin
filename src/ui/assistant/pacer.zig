const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const Allocator = std.mem.Allocator;

const telemetry = @import("../../core/telemetry/telemetry.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const HistoryTurn = types.HistoryTurn;
const FinishedPrompt = types.FinishedPrompt;

const EmitFn = *const fn (*anyopaque, []const u8) anyerror!void;
pub const FinishResult = union(enum) {
    committed,
    presentation_failed: anyerror,
};

// A result acknowledges history. An error retains the finish for settlement.
const FinishFn = *const fn (*anyopaque, FinishedPrompt) anyerror!FinishResult;

pub const DeferredFinishCommit = enum {
    uncommitted,
    committed,
};

const DeferredPresentationCallbacks = struct {
    ctx: *anyopaque,
    append_history: *const fn (*anyopaque, *const FinishedPrompt) anyerror!DeferredFinishCommit,
};

const FlushResult = enum {
    drained,
    blocked,
};

pub const TickCallbacks = struct {
    emit_ctx: *anyopaque,
    emit_fn: EmitFn,
    finish_ctx: *anyopaque,
    finish_fn: FinishFn,
};

pub const SgrState = struct {
    /// The tracked foreground open. Theme-owned slots re-resolve at restore
    /// time so live theme flips retint mid-stream; anything else restores
    /// with its original bytes.
    const Foreground = enum { none, inline_code, link, other };

    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    fg: Foreground = .none,
    fg_buf: [24]u8 = undefined,
    fg_len: u8 = 0,

    pub fn isActive(self: SgrState) bool {
        return self.bold or self.dim or self.italic or self.underline or self.strike or self.fg != .none;
    }

    /// Update based on a complete ANSI sequence (including `\x1b[` prefix and
    /// terminator). Unrecognized sequences are ignored, so non-SGR escapes
    /// (cursor moves, erasures, etc.) do not confuse the tracker.
    pub fn apply(self: *SgrState, seq: []const u8) void {
        if (seq.len < 3) return;
        if (seq[0] != 0x1b or seq[1] != '[') return;
        if (seq[seq.len - 1] != 'm') return;
        const body = seq[2 .. seq.len - 1];

        if (body.len == 0 or std.mem.eql(u8, body, "0")) {
            self.* = .{};
            return;
        }

        // Exact full-body match against the known single-parameter codes the
        // markdown renderer emits; multi-parameter SGRs (e.g. "1;38;5;245")
        // count for every attribute and the color they carry.
        if (std.mem.eql(u8, body, "1")) self.bold = true else if (std.mem.eql(u8, body, "2")) self.dim = true else if (std.mem.eql(u8, body, "3")) self.italic = true else if (std.mem.eql(u8, body, "4")) self.underline = true else if (std.mem.eql(u8, body, "9")) self.strike = true else if (std.mem.eql(u8, body, "22")) {
            self.bold = false;
            self.dim = false;
        } else if (std.mem.eql(u8, body, "23")) self.italic = false else if (std.mem.eql(u8, body, "24")) self.underline = false else if (std.mem.eql(u8, body, "29")) self.strike = false else if (std.mem.eql(u8, body, "39")) {
            self.fg = .none;
        } else {
            // Multi-parameter SGRs (e.g. "1;38;5;245") apply each attribute
            // they carry; color-spec parameters are not attributes.
            if (std.mem.findScalar(u8, body, ';') != null) {
                var params = std.mem.splitScalar(u8, body, ';');
                while (params.next()) |param| {
                    if (std.mem.eql(u8, param, "38") or std.mem.eql(u8, param, "48")) {
                        // Skip the color space and value parameters so their
                        // digits are not mistaken for attributes.
                        if (params.next()) |space| {
                            const skip: usize = if (std.mem.eql(u8, space, "2")) 3 else 1;
                            for (0..skip) |_| _ = params.next();
                        }
                        continue;
                    }
                    if (std.mem.eql(u8, param, "1")) self.bold = true else if (std.mem.eql(u8, param, "2")) self.dim = true else if (std.mem.eql(u8, param, "3")) self.italic = true else if (std.mem.eql(u8, param, "4")) self.underline = true else if (std.mem.eql(u8, param, "9")) self.strike = true;
                }
            }
            if (hasForegroundColor(body)) {
                if (std.mem.eql(u8, seq, shared_theme.current().inline_code_open)) {
                    self.fg = .inline_code;
                } else if (std.mem.eql(u8, seq, shared_theme.current().link_style)) {
                    self.fg = .link;
                } else if (seq.len <= self.fg_buf.len) {
                    @memcpy(self.fg_buf[0..seq.len], seq);
                    self.fg_len = @intCast(seq.len);
                    self.fg = .other;
                }
            }
        }
    }

    /// True when the SGR body sets a foreground color (a 38-prefixed extended
    /// color or a basic 30-37/90-97), including combined forms like 1;38;5;245.
    fn hasForegroundColor(body: []const u8) bool {
        var it = std.mem.splitScalar(u8, body, ';');
        while (it.next()) |param| {
            if (std.mem.eql(u8, param, "38")) return true;
            const value = std.fmt.parseInt(u8, param, 10) catch continue;
            if ((value >= 30 and value <= 37) or (value >= 90 and value <= 97)) return true;
        }
        return false;
    }

    /// Serialize open codes for the currently-active attributes into `buf`.
    /// Returns the number of bytes written. The caller sizes `buf` for five
    /// 4-byte attribute opens plus the active foreground open (bounded at 24 bytes).
    pub fn writeOpens(self: SgrState, buf: []u8) usize {
        var n: usize = 0;
        const append = struct {
            fn f(dst: []u8, pos: *usize, src: []const u8) void {
                @memcpy(dst[pos.* .. pos.* + src.len], src);
                pos.* += src.len;
            }
        }.f;
        if (self.bold) append(buf, &n, "\x1b[1m");
        if (self.dim) append(buf, &n, "\x1b[2m");
        if (self.italic) append(buf, &n, "\x1b[3m");
        if (self.underline) append(buf, &n, "\x1b[4m");
        if (self.strike) append(buf, &n, "\x1b[9m");
        switch (self.fg) {
            .none => {},
            .inline_code => append(buf, &n, shared_theme.current().inline_code_open),
            .link => append(buf, &n, shared_theme.current().link_style),
            .other => append(buf, &n, self.fg_buf[0..self.fg_len]),
        }
        return n;
    }
};

pub const AssistantPacer = struct {
    const max_retained_pending_capacity: usize = 64 * 1024;

    pending: std.ArrayList(u8) = .empty,
    deferred_turn: ?FinishedPrompt = null,
    deferred_started_ns: ?i128 = null,
    /// Tracks which SGR attributes the terminal should have active at the
    /// start of the next emit. Other frame-work (footer, body renders)
    /// between ticks can emit their own `\x1b[0m`, so state is restored
    /// by prefixing each emit with `\x1b[0m` + the active opens.
    sgr: SgrState = .{},

    pub fn deinit(self: *AssistantPacer, alloc: Allocator) void {
        self.pending.deinit(alloc);
        if (self.deferred_turn) |finished| {
            types.freeFinishedPrompt(alloc, finished);
        }
    }

    pub fn hasPending(self: *const AssistantPacer) bool {
        return self.pending.items.len > 0 or self.deferred_turn != null;
    }

    /// True when `tick` would make progress now: a complete UTF-8/ANSI prefix
    /// is pending, or a deferred finish can fire (neutralizing any tail).
    pub fn readyToEmit(self: *const AssistantPacer) bool {
        return self.deferred_turn != null or self.emittablePrefixLen() > 0;
    }

    pub fn hasCompletedAssistantPresentationTail(self: *const AssistantPacer) bool {
        const finished = self.deferred_turn orelse return false;
        return finished.terminal_outcome != null and
            finished.terminal_outcome.? == .completed and
            finished.summary != null and
            finished.turn == .assistant;
    }

    pub fn completedAssistantPresentationTokenProgress(self: *const AssistantPacer) ?types.TurnTokenProgress {
        if (!self.hasCompletedAssistantPresentationTail()) return null;
        return self.deferred_turn.?.summary.?.token_progress;
    }

    pub fn enqueue(self: *AssistantPacer, alloc: Allocator, text: []const u8) !void {
        try self.pending.appendSlice(alloc, text);
    }

    pub fn rethemeInlineCode(self: *AssistantPacer, alloc: Allocator, light: bool) !void {
        const from = shared_theme.builtin(!light).inline_code_open;
        const to = shared_theme.builtin(light).inline_code_open;
        if (from.len == 0 or std.mem.eql(u8, from, to)) return;

        // The tracker restores theme-owned opens from the active theme; only
        // queued bytes need rewriting. Each open has a single leading ESC, so
        // matches cannot overlap and can be visited from either end.
        if (to.len > from.len) {
            var read_end = self.pending.items.len;
            const matches = std.mem.count(u8, self.pending.items, from);
            if (matches == 0) return;

            // Reserve before changing any queued bytes. Then work backwards
            // so longer opens cannot overwrite unread text.
            var write_end = read_end + matches * (to.len - from.len);
            try self.pending.resize(alloc, write_end);
            const bytes = self.pending.items;
            while (std.mem.findLast(u8, bytes[0..read_end], from)) |start| {
                const suffix_start = start + from.len;
                const suffix_len = read_end - suffix_start;
                write_end -= suffix_len;
                @memmove(bytes[write_end..][0..suffix_len], bytes[suffix_start..read_end]);
                write_end -= to.len;
                @memcpy(bytes[write_end..][0..to.len], to);
                read_end = start;
            }
        } else {
            const bytes = self.pending.items;
            var read_pos: usize = 0;
            var write_pos: usize = 0;
            while (std.mem.findPos(u8, bytes, read_pos, from)) |start| {
                const prefix_len = start - read_pos;
                if (write_pos != read_pos) @memmove(bytes[write_pos..][0..prefix_len], bytes[read_pos..start]);
                write_pos += prefix_len;
                @memcpy(bytes[write_pos..][0..to.len], to);
                write_pos += to.len;
                read_pos = start + from.len;
            }
            if (write_pos != read_pos) {
                const tail = bytes[read_pos..];
                @memmove(bytes[write_pos..][0..tail.len], tail);
                self.pending.items.len = write_pos + tail.len;
            }
        }
    }

    pub fn deferFinish(self: *AssistantPacer, alloc: Allocator, finished: FinishedPrompt) !bool {
        if (self.pending.items.len == 0) return false;
        if (self.deferred_turn) |old| {
            types.freeFinishedPrompt(alloc, old);
            self.deferred_turn = null;
        }
        self.deferred_turn = try types.dupeFinishedPrompt(alloc, finished);
        self.deferred_started_ns = null;
        return true;
    }

    pub fn clear(self: *AssistantPacer, alloc: Allocator) void {
        self.clearPending(alloc);
        if (self.deferred_turn) |finished| {
            types.freeFinishedPrompt(alloc, finished);
            self.deferred_turn = null;
        }
        self.deferred_started_ns = null;
        self.sgr = .{};
    }

    pub fn discardDeferredPresentationForVisualEpoch(
        self: *AssistantPacer,
        alloc: Allocator,
        callbacks: DeferredPresentationCallbacks,
    ) !bool {
        const finished = self.deferred_turn orelse return true;
        if (try callbacks.append_history(callbacks.ctx, &finished) == .uncommitted) return false;

        self.deferred_turn = null;
        types.freeFinishedPrompt(alloc, finished);
        self.clearPending(alloc);
        self.deferred_started_ns = null;
        self.sgr = .{};
        return true;
    }

    pub fn tick(self: *AssistantPacer, alloc: Allocator, now_ns: i128, cb: TickCallbacks) !void {
        if (self.pending.items.len == 0) {
            try self.fireDeferredFinish(alloc, now_ns, cb);
            return;
        }

        if (self.deferred_turn != null and self.deferred_started_ns == null) {
            self.deferred_started_ns = now_ns;
        }

        if (try self.emitPendingBlock(alloc, cb) == .drained or self.deferred_turn != null) {
            if (self.pending.items.len > 0) try self.neutralizeIncompleteTail(alloc, cb);
            try self.fireDeferredFinish(alloc, now_ns, cb);
        }
    }

    pub fn flushPresentationAtBoundary(
        self: *AssistantPacer,
        alloc: Allocator,
        now_ns: i128,
        cb: TickCallbacks,
    ) !void {
        if (self.pending.items.len > 0) {
            switch (try self.emitPendingBlock(alloc, cb)) {
                .drained => {},
                .blocked => try self.neutralizeIncompleteTail(alloc, cb),
            }
        }
        try self.fireDeferredFinish(alloc, now_ns, cb);
    }

    fn clearPending(self: *AssistantPacer, alloc: Allocator) void {
        if (self.pending.capacity > max_retained_pending_capacity) {
            self.pending.clearAndFree(alloc);
        } else {
            self.pending.clearRetainingCapacity();
        }
    }

    fn emitPendingBlock(self: *AssistantPacer, alloc: Allocator, cb: TickCallbacks) !FlushResult {
        try self.emitCompletePrefix(cb);
        if (self.pending.items.len == 0) {
            if (self.pending.capacity > max_retained_pending_capacity) {
                self.pending.clearAndFree(alloc);
            }
            return .drained;
        }
        return .blocked;
    }

    fn neutralizeIncompleteTail(self: *AssistantPacer, alloc: Allocator, cb: TickCallbacks) !void {
        const tail = self.pending.items;
        if (tail[0] == 0x1b) {
            const kind: []const u8 = if (tail.len == 1)
                "escape"
            else if (tail[1] == '[')
                "csi"
            else if (tail[1] == ']')
                "osc"
            else
                "escape";
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            telemetry.log(
                .warn,
                "ui_activity",
                .{},
                "neutralized incomplete assistant control tail kind={s} bytes={d}",
                .{ kind, tail.len },
            );
        } else {
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            telemetry.log(
                .warn,
                "ui_activity",
                .{},
                "neutralized incomplete assistant utf8 tail bytes={d}",
                .{tail.len},
            );
        }

        self.clearPending(alloc);
        self.sgr = .{};
    }

    fn fireDeferredFinish(self: *AssistantPacer, alloc: Allocator, now_ns: i128, cb: TickCallbacks) !void {
        if (self.deferred_turn) |finished| {
            const started_ns = self.deferred_started_ns;
            var callback_finished = finished;
            if (callback_finished.summary) |*summary| {
                const started = started_ns orelse now_ns;
                if (now_ns > started) {
                    summary.turn_duration_ms += @intCast(@divFloor(now_ns - started, std.time.ns_per_ms));
                }
            }
            const result = try cb.finish_fn(cb.finish_ctx, callback_finished);
            self.deferred_turn = null;
            self.deferred_started_ns = null;
            types.freeFinishedPrompt(alloc, finished);
            switch (result) {
                .committed => {},
                .presentation_failed => |err| return err,
            }
        }
    }

    fn emitCompletePrefix(self: *AssistantPacer, cb: TickCallbacks) !void {
        const i = self.emittablePrefixLen();
        if (i == 0) return;

        // Restore tracked SGR state because other renderers may reset it between ticks.
        if (self.sgr.isActive()) {
            var prefix_buf: [96]u8 = undefined;
            const reset = "\x1b[0m";
            @memcpy(prefix_buf[0..reset.len], reset);
            const opens_len = self.sgr.writeOpens(prefix_buf[reset.len..]);
            try cb.emit_fn(cb.emit_ctx, prefix_buf[0 .. reset.len + opens_len]);
        }

        try cb.emit_fn(cb.emit_ctx, self.pending.items[0..i]);
        self.updateSgrFromEmitted(self.pending.items[0..i]);
        self.consume(i);
    }

    fn emittablePrefixLen(self: *const AssistantPacer) usize {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const first = self.pending.items[i];
            if (first == 0x1b) {
                // Keep ANSI sequences atomic and hold incomplete tails for a later tick.
                const end = display_width.ansiSequenceEnd(self.pending.items, i);
                if (end > i) {
                    if (!ansiSequenceComplete(self.pending.items, i, end)) break;
                    i = end;
                    continue;
                }
            }
            const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
            if (i + len > self.pending.items.len) break;
            i += len;
        }
        return i;
    }

    fn updateSgrFromEmitted(self: *AssistantPacer, bytes: []const u8) void {
        var idx: usize = 0;
        while (idx < bytes.len) {
            if (bytes[idx] == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, idx);
                if (end > idx) self.sgr.apply(bytes[idx..end]);
                idx = if (end > idx) end else idx + 1;
                continue;
            }
            idx += 1;
        }
    }

    fn ansiSequenceComplete(bytes: []const u8, start: usize, end: usize) bool {
        if (end <= start + 1) return false;
        const kind = bytes[start + 1];
        if (kind == '[') {
            if (end <= start + 2) return false;
            const last = bytes[end - 1];
            return last >= '@' and last <= '~';
        }
        if (kind == ']') {
            if (end <= start + 2) return false;
            const last = bytes[end - 1];
            if (last == 0x07) return true;
            if (end >= start + 4 and bytes[end - 2] == 0x1b and last == '\\') return true;
            return false;
        }
        return end == start + 2;
    }

    fn consume(self: *AssistantPacer, byte_count: usize) void {
        const remaining = self.pending.items.len - byte_count;
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.pending.items[0..remaining], self.pending.items[byte_count..]);
        }
        self.pending.items.len = remaining;
    }
};

const TestCapture = struct {
    emitted: std.ArrayList(u8) = .empty,
    finish_count: usize = 0,

    fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        try self.emitted.appendSlice(std.testing.allocator, text);
    }

    fn finish(ctx: *anyopaque, _: FinishedPrompt) anyerror!FinishResult {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.finish_count += 1;
        return .committed;
    }

    fn callbacks(self: *TestCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = TestCapture.emit,
            .finish_ctx = self,
            .finish_fn = TestCapture.finish,
        };
    }

    fn deinit(self: *TestCapture) void {
        self.emitted.deinit(std.testing.allocator);
    }
};

fn makeAssistantTurn(alloc: Allocator) !HistoryTurn {
    return .{ .assistant = .{
        .user = .{
            .text = try mem_utils.dupe(alloc, "u"),
            .images = &.{},
        },
        .assistant = try mem_utils.dupe(alloc, "a"),
    } };
}

test "incomplete UTF-8 or ANSI tail is held until the rest arrives" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { head: []const u8, held: []const u8, rest: []const u8, emitted: []const u8 }{
        // 0xc3 begins a two-byte sequence.
        .{ .head = &.{0xc3}, .held = &.{0xc3}, .rest = &.{0xa1}, .emitted = "á" },
        .{ .head = "x\x1b[1", .held = "\x1b[1", .rest = "my", .emitted = "x\x1b[1my" },
    };
    for (cases) |case| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, case.head);
        try pacer.tick(alloc, 0, cap.callbacks());
        try pacer.tick(alloc, 3 * std.time.ns_per_ms, cap.callbacks());
        try std.testing.expectEqualStrings(case.head[0 .. case.head.len - case.held.len], cap.emitted.items);
        try std.testing.expectEqualStrings(case.held, pacer.pending.items);

        try pacer.enqueue(alloc, case.rest);
        try pacer.tick(alloc, 100 * std.time.ns_per_ms, cap.callbacks());
        try std.testing.expectEqualStrings(case.emitted, cap.emitted.items);
    }
}

test "presentation boundary neutralizes only the incomplete ANSI or UTF-8 tail" {
    const alloc = std.testing.allocator;

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, "visible\x1b[1");
        try pacer.tick(alloc, 0, cap.callbacks());
        try pacer.tick(alloc, 100 * std.time.ns_per_ms, cap.callbacks());
        try std.testing.expectEqualStrings("visible", cap.emitted.items);
        try pacer.flushPresentationAtBoundary(alloc, 100 * std.time.ns_per_ms, cap.callbacks());

        try std.testing.expectEqualStrings("visible\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(!pacer.hasPending());
        try std.testing.expect(!pacer.sgr.isActive());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, &.{0xc3});
        try pacer.flushPresentationAtBoundary(alloc, 0, cap.callbacks());

        try std.testing.expectEqualStrings("\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(!pacer.hasPending());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, "visible\x1b]52;c;unsafe");
        try pacer.tick(alloc, 0, cap.callbacks());
        try pacer.tick(alloc, 100 * std.time.ns_per_ms, cap.callbacks());
        try pacer.flushPresentationAtBoundary(alloc, 100 * std.time.ns_per_ms, cap.callbacks());

        try std.testing.expectEqualStrings("visible\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(std.mem.find(u8, cap.emitted.items, "52;c;unsafe") == null);
        try std.testing.expect(!pacer.hasPending());
    }
}

test "presentation boundary preserves callback errors and pending bytes" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    try pacer.enqueue(alloc, "\x1b[1");

    const Failing = struct {
        fn emit(_: *anyopaque, _: []const u8) anyerror!void {
            return error.InjectedEmitFailure;
        }

        fn finish(_: *anyopaque, _: FinishedPrompt) anyerror!FinishResult {
            return .committed;
        }
    };
    var ctx: u8 = 0;
    const callbacks: TickCallbacks = .{
        .emit_ctx = &ctx,
        .emit_fn = Failing.emit,
        .finish_ctx = &ctx,
        .finish_fn = Failing.finish,
    };

    try std.testing.expectError(
        error.InjectedEmitFailure,
        pacer.flushPresentationAtBoundary(alloc, 0, callbacks),
    );
    try std.testing.expectEqualStrings("\x1b[1", pacer.pending.items);
}

test "deferred finish retains unacknowledged history without retrying committed presentation" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |committed| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        const Finish = struct {
            committed: bool,
            fail: bool = true,
            commits: usize = 0,

            fn run(raw: *anyopaque, _: FinishedPrompt) !FinishResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (self.fail and !self.committed) return error.InjectedPersistenceFailure;
                self.commits += 1;
                if (self.fail) return .{ .presentation_failed = error.InjectedPresentationFailure };
                return .committed;
            }
        };
        var finish = Finish{ .committed = committed };
        var callbacks = cap.callbacks();
        callbacks.finish_ctx = &finish;
        callbacks.finish_fn = Finish.run;
        try pacer.enqueue(alloc, "tail");
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(try pacer.deferFinish(alloc, .{ .turn = turn }));
        try std.testing.expectError(
            if (committed) error.InjectedPresentationFailure else error.InjectedPersistenceFailure,
            pacer.tick(alloc, 0, callbacks),
        );
        try std.testing.expectEqual(!committed, pacer.deferred_turn != null);
        finish.fail = false;
        try pacer.tick(alloc, 1, callbacks);
        try std.testing.expectEqual(@as(usize, 1), finish.commits);
        try std.testing.expect(!pacer.hasPending());
    }
}

test "finished presentation closes an incomplete text tail" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    try pacer.enqueue(alloc, "body \xe2\x82");
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expect(pacer.hasPending());
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(try pacer.deferFinish(alloc, .{ .turn = turn }));
    try pacer.tick(alloc, 1, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expect(std.unicode.utf8ValidateSlice(cap.emitted.items));
    try pacer.tick(alloc, 2, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
}

test "visual epoch discard retains uncommitted deferred finish and drops committed presentation" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    try pacer.enqueue(alloc, "stale presentation");
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(try pacer.deferFinish(alloc, .{ .turn = turn }));

    const Capture = struct {
        outcome: DeferredFinishCommit = .uncommitted,
        calls: usize = 0,

        fn append(ctx: *anyopaque, _: *const FinishedPrompt) anyerror!DeferredFinishCommit {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return self.outcome;
        }
    };
    var capture = Capture{};
    const callbacks: DeferredPresentationCallbacks = .{
        .ctx = &capture,
        .append_history = Capture.append,
    };

    try std.testing.expect(!try pacer.discardDeferredPresentationForVisualEpoch(alloc, callbacks));
    try std.testing.expect(pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 1), capture.calls);

    capture.outcome = .committed;
    try std.testing.expect(try pacer.discardDeferredPresentationForVisualEpoch(alloc, callbacks));
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
}

test "theme-supplied inline code color is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var custom = shared_theme.reirin_dark;
    custom.inline_code_open = "\x1b[38;2;130;210;206m";
    shared_theme.activate(custom);

    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[38;2;130;210;206mcode");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[39m done");
    try pacer.tick(alloc, 1, cap.callbacks());

    try std.testing.expect(std.mem.indexOf(
        u8,
        cap.emitted.items,
        "code\x1b[0m\x1b[38;2;130;210;206m\x1b[39m done",
    ) != null);
}

test "theme change retints active code before the next block" {
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const dark = shared_theme.reirin_dark.inline_code_open;
    const light = shared_theme.reirin_light.inline_code_open;
    shared_theme.activate(shared_theme.reirin_dark);
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, dark ++ "code");
    try pacer.tick(alloc, 0, cap.callbacks());
    const emitted_before_theme_change = cap.emitted.items.len;

    try pacer.enqueue(alloc, " continues\x1b[39m then " ++ dark ++ "more\x1b[39m");
    shared_theme.activate(shared_theme.reirin_light);
    try pacer.rethemeInlineCode(alloc, true);
    try pacer.tick(alloc, 1, cap.callbacks());

    try std.testing.expectEqualStrings(
        "\x1b[0m" ++ light ++ " continues\x1b[39m then " ++ light ++ "more\x1b[39m",
        cap.emitted.items[emitted_before_theme_change..],
    );
}

test "theme retint grows every queued inline code open and preserves the queue on allocation failure" {
    const alloc = std.testing.allocator;
    const light = shared_theme.reirin_light.inline_code_open;
    const dark = shared_theme.reirin_dark.inline_code_open;
    const original = "prefix " ++ light ++ "first\x1b[39m " ++ light ++ light ++ "last\x1b[39m suffix";
    var pacer: AssistantPacer = .{ .pending = try std.ArrayList(u8).initCapacity(alloc, original.len) };
    defer pacer.deinit(alloc);
    try pacer.enqueue(alloc, original);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0, .resize_fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, pacer.rethemeInlineCode(failing.allocator(), false));
    try std.testing.expectEqualStrings(original, pacer.pending.items);

    try pacer.rethemeInlineCode(alloc, false);
    try std.testing.expectEqualStrings(
        "prefix " ++ dark ++ "first\x1b[39m " ++ dark ++ dark ++ "last\x1b[39m suffix",
        pacer.pending.items,
    );
}

test "underline style is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[4mHeading");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[24m");
    try pacer.tick(alloc, 1, cap.callbacks());

    try std.testing.expect(std.mem.indexOf(
        u8,
        cap.emitted.items,
        "Heading\x1b[0m\x1b[4m\x1b[24m",
    ) != null);
}

test "any foreground color restores after a row reset, not just known opens" {
    var sgr: SgrState = .{};
    sgr.apply("\x1b[38;5;204m");
    try std.testing.expect(sgr.fg == .other);

    var opens: [32]u8 = undefined;
    const opens_len = sgr.writeOpens(&opens);
    try std.testing.expectEqualStrings("\x1b[38;5;204m", opens[0..opens_len]);

    // Combined forms carry the color with the attribute.
    sgr.apply("\x1b[1;38;2;255;0;0m");
    try std.testing.expect(sgr.fg == .other);
    try std.testing.expect(sgr.bold);
    const combined_len = sgr.writeOpens(&opens);
    try std.testing.expectEqualStrings("\x1b[1m\x1b[1;38;2;255;0;0m", opens[0..combined_len]);

    sgr.apply("\x1b[39m");
    try std.testing.expect(sgr.fg == .none);
    try std.testing.expect(sgr.bold);
}
