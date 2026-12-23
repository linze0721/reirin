//! Startup Tern Surface Protocol (TSP) handshake probe, combined with Kitty
//! graphics and DA1 probing so non-Tern terminals pay zero extra round-trip
//! latency. Supports tmux `@tern-tsp` discovery and `allow-set-title` restore.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const graphics_protocol = @import("../terminal/graphics_protocol.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;

pub const TspPreference = enum {
    auto,
    on,
    off,
};

pub const ProbePlan = enum {
    skip,
    tmux_tsp,
    hello_and_da1,
};

pub const ProbeOutcome = struct {
    hello: ?protocol.HelloReply = null,
    tmux_title_disabled: bool = false,
    kitty_graphics: bool = false,
    sixel: bool = false,

    pub fn deinit(self: *ProbeOutcome, alloc: Allocator) void {
        if (self.hello) |*h| h.deinit(alloc);
        self.hello = null;
    }
};

pub const default_timeout_ms: u32 = 150;
pub const tmux_timeout_ms: u32 = 600;
const max_probe_bytes: usize = 8192;

pub const default_program_features = [_][]const u8{ "edit", "undo", "send" };

/// Probe policy, applied in order:
/// 1. Explicit `off` preference skips TSP.
/// 2. `TERM=dumb` or `TERM=linux` skips TSP.
/// 3. Non-empty `NO_COLOR` skips TSP.
/// 4. `screen` (`STY`) or `zellij` (`ZELLIJ`) swallow APC strings: skip.
/// 5. Inside `tmux` (`TMUX`), use `@tern-tsp` gated probe without DA1 fence.
/// 6. Otherwise send combined TSP `hello` + Kitty graphics + DA1 probe.
pub fn probePlanForValues(
    pref: TspPreference,
    term: ?[]const u8,
    sty: ?[]const u8,
    zellij: ?[]const u8,
    tmux: ?[]const u8,
    no_color: ?[]const u8,
) ProbePlan {
    if (pref == .off) return .skip;
    if (term) |v| {
        if (std.mem.eql(u8, v, "dumb") or std.mem.eql(u8, v, "linux")) return .skip;
    }
    if (no_color) |v| {
        if (v.len > 0) return .skip;
    }
    if (sty != null or zellij != null) return .skip;
    if (tmux != null) return .tmux_tsp;
    return .hello_and_da1;
}

pub const ParsedProbe = struct {
    hello: ?protocol.HelloReply = null,
    da1_complete: bool = false,
    kitty_graphics: bool = false,
    sixel: bool = false,

    pub fn deinit(self: *ParsedProbe, alloc: Allocator) void {
        if (self.hello) |*h| h.deinit(alloc);
        self.hello = null;
    }
};

/// Parses a combined startup probe reply stream containing any combination of
/// a TSP `hello` reply (`ESC _ tsp;r;... ESC \` or Windows `ESC ] 877;tsp;r;...`),
/// a Kitty graphics reply, and a DA1 sentinel (`ESC [ ? ... c`).
pub fn parseCombinedProbeResponse(alloc: Allocator, bytes: []const u8) !ParsedProbe {
    var out: ParsedProbe = .{};
    errdefer out.deinit(alloc);

    const gfx = graphics_protocol.parseProbeResponse(bytes);
    out.da1_complete = gfx.da1_complete;
    out.kitty_graphics = gfx.kitty_graphics;
    out.sixel = gfx.sixel;

    var parser: protocol.InputParser = .{};
    defer parser.deinit(alloc);
    for (bytes) |b| {
        switch (try parser.feed(alloc, b)) {
            .pending, .forward => {},
            .message => |msg_val| {
                var msg = msg_val;
                defer msg.deinit(alloc);
                if (msg.verb == 'r' and out.hello == null) {
                    if (protocol.HelloReply.parseFromJson(alloc, msg.body)) |hello| {
                        out.hello = hello;
                    } else |_| {}
                }
            },
        }
    }
    return out;
}

/// Runs the combined TSP + graphics + DA1 startup probe on `terminal`.
/// `terminal` must implement `writeAll([]const u8)`, `pollInput(i32)`, and `read([]u8)`.
pub fn detect(
    alloc: Allocator,
    terminal: anytype,
    pref: TspPreference,
    app_version: []const u8,
    timeout_ms: u32,
) !ProbeOutcome {
    if (comptime builtin.os.tag == .wasi) return .{};

    const term = io_mod.getenv("TERM");
    const sty = io_mod.getenv("STY");
    const zellij = io_mod.getenv("ZELLIJ");
    const tmux = io_mod.getenv("TMUX");
    const no_color = io_mod.getenv("NO_COLOR");

    const plan = probePlanForValues(pref, term, sty, zellij, tmux, no_color);
    switch (plan) {
        .skip => {
            const gfx = graphics_protocol.detect(terminal, graphics_protocol.default_timeout_ms);
            return .{ .kitty_graphics = gfx.kitty_graphics, .sixel = gfx.sixel };
        },
        .tmux_tsp => {
            if (!checkTmuxTernTspOption(alloc)) {
                const gfx = graphics_protocol.detect(terminal, graphics_protocol.default_timeout_ms);
                return .{ .kitty_graphics = gfx.kitty_graphics, .sixel = gfx.sixel };
            }
            const pane = io_mod.getenv("TMUX_PANE");
            const disabled = setTmuxAllowSetTitleOff(alloc, pane);
            errdefer if (disabled) restoreTmuxAllowSetTitle(alloc, pane);

            var query: std.ArrayList(u8) = .empty;
            defer query.deinit(alloc);
            try protocol.writeQueryHello(alloc, &query, "reirin", app_version, &default_program_features);
            terminal.writeAll(query.items) catch {
                if (disabled) restoreTmuxAllowSetTitle(alloc, pane);
                return .{};
            };
            var parsed = try readProbeLoop(alloc, terminal, false, @max(timeout_ms, tmux_timeout_ms));
            errdefer parsed.deinit(alloc);
            if (parsed.hello == null) {
                if (disabled) restoreTmuxAllowSetTitle(alloc, pane);
                return .{ .kitty_graphics = parsed.kitty_graphics, .sixel = parsed.sixel };
            }
            return .{
                .hello = parsed.hello,
                .tmux_title_disabled = disabled,
                .kitty_graphics = parsed.kitty_graphics,
                .sixel = parsed.sixel,
            };
        },
        .hello_and_da1 => {
            var query: std.ArrayList(u8) = .empty;
            defer query.deinit(alloc);
            try protocol.writeQueryHello(alloc, &query, "reirin", app_version, &default_program_features);
            try query.appendSlice(alloc, graphics_protocol.query_sequence);
            terminal.writeAll(query.items) catch return .{};
            const parsed = try readProbeLoop(alloc, terminal, true, timeout_ms);
            return .{
                .hello = parsed.hello,
                .kitty_graphics = parsed.kitty_graphics,
                .sixel = parsed.sixel,
            };
        },
    }
}

fn readProbeLoop(alloc: Allocator, terminal: anytype, wait_for_da1: bool, timeout_ms: u32) !ParsedProbe {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    const deadline = io_mod.milliTimestamp() + @as(i64, timeout_ms);
    var scratch: [256]u8 = undefined;

    while (buf.items.len < max_probe_bytes) {
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) break;
        const wait_ms: i32 = @intCast(@min(remaining, 250));
        const polled = terminal.pollInput(wait_ms) catch break;
        if (polled.closed() or !polled.readable) break;
        const n = terminal.read(&scratch) catch break;
        if (n == 0) break;
        try buf.appendSlice(alloc, scratch[0..n]);

        var parsed = try parseCombinedProbeResponse(alloc, buf.items);
        if ((wait_for_da1 and parsed.da1_complete) or (!wait_for_da1 and parsed.hello != null)) {
            return parsed;
        }
        parsed.deinit(alloc);
    }
    return parseCombinedProbeResponse(alloc, buf.items);
}

fn checkTmuxTernTspOption(alloc: Allocator) bool {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return false;
    const io = io_mod.getIo();
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "tmux", "show-options", "-qv", "@tern-tsp" },
    }) catch return false;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    return res.term == .exited and res.term.exited == 0 and std.mem.trim(u8, res.stdout, " \t\r\n").len > 0;
}

fn setTmuxAllowSetTitleOff(alloc: Allocator, tmux_pane: ?[]const u8) bool {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return false;
    const pane = tmux_pane orelse return false;
    const io = io_mod.getIo();
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "tmux", "set-option", "-p", "-t", pane, "allow-set-title", "off" },
    }) catch return false;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

pub fn restoreTmuxAllowSetTitle(alloc: Allocator, tmux_pane: ?[]const u8) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const pane = tmux_pane orelse return;
    const io = io_mod.getIo();
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "tmux", "set-option", "-pu", "-t", pane, "allow-set-title" },
    }) catch return;
    alloc.free(res.stdout);
    alloc.free(res.stderr);
}

test "probePlanForValues respects preference, dumb, NO_COLOR, screen, zellij, and tmux" {
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.off, "xterm-256color", null, null, null, null));
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.auto, "dumb", null, null, null, null));
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.auto, "linux", null, null, null, null));
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.auto, "xterm-256color", null, null, null, "1"));
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.auto, "xterm-256color", "123.pts", null, null, null));
    try std.testing.expectEqual(ProbePlan.skip, probePlanForValues(.auto, "xterm-256color", null, "0", null, null));
    try std.testing.expectEqual(ProbePlan.tmux_tsp, probePlanForValues(.auto, "tmux-256color", null, null, "/tmp/tmux", null));
    try std.testing.expectEqual(ProbePlan.hello_and_da1, probePlanForValues(.auto, "xterm-256color", null, null, null, null));
}

test "parseCombinedProbeResponse extracts TSP hello, Kitty OK, and DA1 Sixel together" {
    const response =
        "\x1b_tsp;r;{\"r\":\"hello\",\"v\":1,\"term\":\"tern\",\"ver\":\"0.9.34\",\"features\":[\"blobs\",\"font\"],\"apc\":65536,\"credits\":2,\"cols\":120,\"dark\":true}\x1b\\" ++
        "\x1b_Gi=31337;OK\x1b\\" ++
        "\x1b[?62;4;52c";
    var parsed = try parseCombinedProbeResponse(std.testing.allocator, response);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expect(parsed.da1_complete);
    try std.testing.expect(parsed.kitty_graphics);
    try std.testing.expect(parsed.sixel);
    try std.testing.expect(parsed.hello != null);
    try std.testing.expectEqualStrings("tern", parsed.hello.?.term);
    try std.testing.expect(parsed.hello.?.features.font);
}

test "parseCombinedProbeResponse handles non-Tern DA1-only reply cleanly" {
    var parsed = try parseCombinedProbeResponse(std.testing.allocator, "\x1b[?62;52c");
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expect(parsed.da1_complete);
    try std.testing.expect(parsed.hello == null);
    try std.testing.expect(!parsed.kitty_graphics);
    try std.testing.expect(!parsed.sixel);
}
