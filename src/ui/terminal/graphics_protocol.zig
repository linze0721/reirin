const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");

pub const GraphicsCapabilities = struct {
    kitty_graphics: bool = false,
    sixel: bool = false,
};

pub const default_timeout_ms: u32 = 120;

/// A one-pixel Kitty query (`a=q` never displays) followed by DA1. Every
/// terminal answers DA1, so its reply fences the probe: a Kitty reply, if
/// any, arrives first.
pub const kitty_query = "\x1b_Gi=31337,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
pub const da1_query = "\x1b[c";
pub const query_sequence = kitty_query ++ da1_query;
pub const kitty_delete_all = "\x1b_Ga=d,d=A\x1b\\";

const kitty_query_id = "31337";
const max_response_bytes = 256;

pub const ProbeParseResult = struct {
    kitty_graphics: bool = false,
    sixel: bool = false,
    da1_complete: bool = false,
};

pub const ProbePlan = enum {
    skip,
    /// tmux forwards an unwrapped APC to the outer terminal or prints it, so
    /// only DA1 (which tmux answers itself) is safe there.
    da1_only,
    kitty_and_da1,

    pub fn query(self: ProbePlan) []const u8 {
        return switch (self) {
            .skip => "",
            .da1_only => da1_query,
            .kitty_and_da1 => query_sequence,
        };
    }
};

/// Probe policy, applied in order:
/// 1. TERM=dumb or TERM=linux cannot render graphics: skip.
/// 2. A non-empty NO_COLOR asks for plain output: skip.
/// 3. Inside tmux (TMUX set) never send a raw Kitty APC; query DA1 for Sixel.
/// 4. Otherwise query both Kitty graphics and DA1.
pub fn probePlanForValues(term: ?[]const u8, tmux: ?[]const u8, no_color: ?[]const u8) ProbePlan {
    if (term) |value| {
        if (std.mem.eql(u8, value, "dumb") or std.mem.eql(u8, value, "linux")) return .skip;
    }
    if (no_color) |value| {
        if (value.len > 0) return .skip;
    }
    if (tmux != null) return .da1_only;
    return .kitty_and_da1;
}

pub fn probeEligibleForValues(term: ?[]const u8, tmux: ?[]const u8, no_color: ?[]const u8) bool {
    return probePlanForValues(term, tmux, no_color) != .skip;
}

/// Scans a probe response stream for the Kitty graphics OK reply and a
/// complete DA1 reply. Unrelated bytes between replies are ignored.
pub fn parseProbeResponse(bytes: []const u8) ProbeParseResult {
    var result = ProbeParseResult{};
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |start| {
        const rest = bytes[start..];
        if (std.mem.startsWith(u8, rest, "\x1b_G")) {
            if (parseKittyReply(rest[3..])) |reply| {
                if (reply.ok) result.kitty_graphics = true;
                index = start + 3 + reply.len;
                continue;
            }
        } else if (std.mem.startsWith(u8, rest, "\x1b[?")) {
            if (parseDa1Reply(rest[3..])) |reply| {
                result.da1_complete = true;
                if (reply.sixel) result.sixel = true;
                index = start + 3 + reply.len;
                continue;
            }
        }
        index = start + 1;
    }
    return result;
}

const KittyReply = struct {
    ok: bool,
    len: usize,
};

/// Parses `<keys>;<message><ST|BEL>` after `ESC _ G`.
fn parseKittyReply(bytes: []const u8) ?KittyReply {
    const terminator = std.mem.findAny(u8, bytes, "\x1b\x07") orelse return null;
    const terminator_len: usize = if (bytes[terminator] == 0x07) 1 else 2;
    if (terminator_len == 2 and !std.mem.startsWith(u8, bytes[terminator..], "\x1b\\")) return null;
    const body = bytes[0..terminator];
    const separator = std.mem.findScalar(u8, body, ';') orelse return null;

    var matches_query = false;
    var keys = std.mem.splitScalar(u8, body[0..separator], ',');
    while (keys.next()) |key| {
        if (std.mem.eql(u8, key, "i=" ++ kitty_query_id)) matches_query = true;
    }
    return .{
        .ok = matches_query and std.mem.eql(u8, body[separator + 1 ..], "OK"),
        .len = terminator + terminator_len,
    };
}

const Da1Reply = struct {
    sixel: bool,
    len: usize,
};

/// Parses `<params>c` after `ESC [ ?`; attribute 4 advertises Sixel.
fn parseDa1Reply(bytes: []const u8) ?Da1Reply {
    for (bytes, 0..) |byte, i| {
        switch (byte) {
            '0'...'9', ';' => {},
            'c' => {
                var sixel = false;
                var params = std.mem.splitScalar(u8, bytes[0..i], ';');
                while (params.next()) |param| {
                    if (std.mem.eql(u8, param, "4")) sixel = true;
                }
                return .{ .sixel = sixel, .len = i + 1 };
            },
            else => return null,
        }
    }
    return null;
}

/// Probes the controlling terminal. `terminal` provides `writeAll(bytes)`,
/// `pollInput(timeout_ms: i32)` (a result with `readable` and `closed()`),
/// and `read(out)`. Returns no capabilities when the environment policy
/// skips the probe or the terminal does not answer within `timeout_ms`.
pub fn detect(terminal: anytype, timeout_ms: u32) GraphicsCapabilities {
    if (comptime builtin.os.tag == .wasi) return .{};
    const plan = probePlanForValues(
        io_mod.getenv("TERM"),
        io_mod.getenv("TMUX"),
        io_mod.getenv("NO_COLOR"),
    );
    return detectWithPlan(terminal, plan, timeout_ms);
}

fn detectWithPlan(terminal: anytype, plan: ProbePlan, timeout_ms: u32) GraphicsCapabilities {
    if (plan == .skip) return .{};
    terminal.writeAll(plan.query()) catch return .{};

    var buf: [max_response_bytes]u8 = undefined;
    var len: usize = 0;
    const deadline_ms = io_mod.milliTimestamp() + timeout_ms;

    // Byte reads stop exactly at the DA1 terminator so typed input after the
    // replies stays queued for the input loop.
    while (len < buf.len) {
        const now_ms = io_mod.milliTimestamp();
        if (now_ms >= deadline_ms) break;

        const remaining_ms: i32 = @intCast(deadline_ms - now_ms);
        const poll = terminal.pollInput(remaining_ms) catch break;
        if (poll.closed() or !poll.readable) break;

        const n = terminal.read(buf[len .. len + 1]) catch break;
        if (n == 0) break;
        len += n;
        if (buf[len - 1] == 'c' and parseProbeResponse(buf[0..len]).da1_complete) break;
    }

    const parsed = parseProbeResponse(buf[0..len]);
    return .{
        .kitty_graphics = plan == .kitty_and_da1 and parsed.kitty_graphics,
        .sixel = parsed.sixel,
    };
}

test "probe policy skips dumb, linux, and NO_COLOR and withholds Kitty inside tmux" {
    const cases = [_]struct { term: ?[]const u8, tmux: ?[]const u8, no_color: ?[]const u8, plan: ProbePlan }{
        .{ .term = "dumb", .tmux = null, .no_color = null, .plan = .skip },
        .{ .term = "linux", .tmux = null, .no_color = null, .plan = .skip },
        .{ .term = "dumb", .tmux = "/tmp/tmux-0/default,1,0", .no_color = null, .plan = .skip },
        .{ .term = "xterm-kitty", .tmux = null, .no_color = "1", .plan = .skip },
        .{ .term = "xterm-kitty", .tmux = "/tmp/tmux-0/default,1,0", .no_color = "1", .plan = .skip },
        // An empty NO_COLOR is not a request for plain output.
        .{ .term = "xterm-kitty", .tmux = null, .no_color = "", .plan = .kitty_and_da1 },
        .{ .term = "tmux-256color", .tmux = "/tmp/tmux-0/default,1,0", .no_color = null, .plan = .da1_only },
        .{ .term = "screen", .tmux = "", .no_color = null, .plan = .da1_only },
        .{ .term = "xterm-256color", .tmux = null, .no_color = null, .plan = .kitty_and_da1 },
        .{ .term = null, .tmux = null, .no_color = null, .plan = .kitty_and_da1 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.plan, probePlanForValues(case.term, case.tmux, case.no_color));
        try std.testing.expectEqual(case.plan != .skip, probeEligibleForValues(case.term, case.tmux, case.no_color));
    }
    try std.testing.expectEqualStrings("", ProbePlan.skip.query());
    try std.testing.expectEqualStrings("\x1b[c", ProbePlan.da1_only.query());
    try std.testing.expectEqualStrings(query_sequence, ProbePlan.kitty_and_da1.query());
}

test "probe parser detects Kitty OK and DA1 Sixel across terminators and orderings" {
    const cases = [_]struct { bytes: []const u8, expected: ProbeParseResult }{
        .{
            .bytes = "\x1b_Gi=31337;OK\x1b\\\x1b[?62;22c",
            .expected = .{ .kitty_graphics = true, .da1_complete = true },
        },
        .{
            .bytes = "\x1b_Gi=31337;OK\x07\x1b[?62;4;22c",
            .expected = .{ .kitty_graphics = true, .sixel = true, .da1_complete = true },
        },
        .{ .bytes = "\x1b[?64;1;2;4;6;9;15;18;21;22c", .expected = .{ .sixel = true, .da1_complete = true } },
        .{ .bytes = "\x1b[?4c", .expected = .{ .sixel = true, .da1_complete = true } },
        .{ .bytes = "\x1b[?1;2c", .expected = .{ .da1_complete = true } },
        // Attributes containing the digit 4 are not attribute 4.
        .{ .bytes = "\x1b[?64;14;42c", .expected = .{ .da1_complete = true } },
        // Kitty errors and foreign image ids are not support.
        .{
            .bytes = "\x1b_Gi=31337;ENOTSUPPORTED:graphics\x1b\\\x1b[?62c",
            .expected = .{ .da1_complete = true },
        },
        .{ .bytes = "\x1b_Gi=7;OK\x1b\\\x1b[?62c", .expected = .{ .da1_complete = true } },
        // Unrelated replies around the probe answers are skipped.
        .{
            .bytes = "\x1b[?1u\x1b_Gi=31337;OK\x1b\\\x1b[?62;4c",
            .expected = .{ .kitty_graphics = true, .sixel = true, .da1_complete = true },
        },
        // Incomplete replies are not evidence.
        .{ .bytes = "\x1b_Gi=31337;OK", .expected = .{} },
        .{ .bytes = "\x1b_Gi=31337;OK\x1b\\\x1b[?62;4", .expected = .{ .kitty_graphics = true } },
        .{ .bytes = "", .expected = .{} },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, parseProbeResponse(case.bytes));
    }
}

const FakeTerminal = struct {
    const PollResult = struct {
        readable: bool,

        fn closed(_: PollResult) bool {
            return false;
        }
    };

    reply: []const u8,
    read_index: usize = 0,
    written: [query_sequence.len]u8 = undefined,
    written_len: usize = 0,

    fn writeAll(self: *FakeTerminal, bytes: []const u8) !void {
        @memcpy(self.written[self.written_len..][0..bytes.len], bytes);
        self.written_len += bytes.len;
    }

    fn pollInput(self: *FakeTerminal, _: i32) !PollResult {
        return .{ .readable = self.read_index < self.reply.len };
    }

    fn read(self: *FakeTerminal, out: []u8) !usize {
        const n = @min(out.len, self.reply.len - self.read_index);
        @memcpy(out[0..n], self.reply[self.read_index..][0..n]);
        self.read_index += n;
        return n;
    }
};

test "live probe writes the planned query and stops reading at the DA1 terminator" {
    var kitty = FakeTerminal{ .reply = "\x1b_Gi=31337;OK\x1b\\\x1b[?62;4c" ++ "typed" };
    try std.testing.expectEqual(
        GraphicsCapabilities{ .kitty_graphics = true, .sixel = true },
        detectWithPlan(&kitty, .kitty_and_da1, default_timeout_ms),
    );
    try std.testing.expectEqualStrings(query_sequence, kitty.written[0..kitty.written_len]);
    try std.testing.expectEqualStrings("typed", kitty.reply[kitty.read_index..]);

    // Inside tmux a passed-through Kitty reply is still not trusted.
    var tmux = FakeTerminal{ .reply = "\x1b_Gi=31337;OK\x1b\\\x1b[?62;4c" };
    try std.testing.expectEqual(
        GraphicsCapabilities{ .sixel = true },
        detectWithPlan(&tmux, .da1_only, default_timeout_ms),
    );
    try std.testing.expectEqualStrings(da1_query, tmux.written[0..tmux.written_len]);

    var skipped = FakeTerminal{ .reply = "\x1b[?62;4c" };
    try std.testing.expectEqual(GraphicsCapabilities{}, detectWithPlan(&skipped, .skip, default_timeout_ms));
    try std.testing.expectEqual(@as(usize, 0), skipped.written_len);
    try std.testing.expectEqual(@as(usize, 0), skipped.read_index);

    var silent = FakeTerminal{ .reply = "" };
    try std.testing.expectEqual(GraphicsCapabilities{}, detectWithPlan(&silent, .kitty_and_da1, default_timeout_ms));
}
