//! Server-Sent Events framing shared by the MCP HTTP transports.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;

const max_retry_ms: u32 = 60_000;

/// What a transport needs from the stream beyond `data`.
pub const Mode = enum {
    /// Only non-empty `data` makes an event; `event`, `id` and `retry` are
    /// ignored. Streamable HTTP request streams carry nothing else.
    data_only,
    /// `event`, `id` and `retry` are kept, and an event with empty data or
    /// only those fields is still dispatched. Resumable streams rely on
    /// such priming events for Last-Event-ID and reconnect delays.
    full,
};

pub const Event = struct {
    kind: ?[]u8 = null,
    data: []u8,
    id: ?[]u8 = null,
    retry_ms: ?u32 = null,

    pub fn deinit(self: *Event, alloc: Allocator) void {
        if (self.kind) |value| mem_utils.free(alloc, value);
        mem_utils.free(alloc, self.data);
        if (self.id) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

/// Incremental CR, LF and CRLF framing. A zero `max_total_bytes` or
/// `max_events` leaves that bound off; `max_event_bytes` always applies.
pub const Parser = struct {
    alloc: Allocator,
    mode: Mode,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    kind: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    retry_ms: ?u32 = null,
    saw_data: bool = false,
    saw_kind: bool = false,
    saw_id: bool = false,
    saw_retry: bool = false,
    total_bytes: usize = 0,
    event_count: usize = 0,
    max_total_bytes: usize,
    max_event_bytes: usize,
    max_events: usize,
    pending_cr: bool = false,

    pub fn init(
        alloc: Allocator,
        mode: Mode,
        max_total_bytes: usize,
        max_event_bytes: usize,
        max_events: usize,
    ) Parser {
        return .{
            .alloc = alloc,
            .mode = mode,
            .max_total_bytes = max_total_bytes,
            .max_event_bytes = max_event_bytes,
            .max_events = max_events,
        };
    }

    pub fn deinit(self: *Parser) void {
        self.line.deinit(self.alloc);
        self.data.deinit(self.alloc);
        self.kind.deinit(self.alloc);
        self.id.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn feed(self: *Parser, chunk: []const u8, events: *std.ArrayList(Event)) !void {
        self.total_bytes = std.math.add(usize, self.total_bytes, chunk.len) catch
            return error.ResponseTooLarge;
        if (self.max_total_bytes != 0 and self.total_bytes > self.max_total_bytes) {
            return error.ResponseTooLarge;
        }

        for (chunk) |byte| {
            if (self.pending_cr) {
                self.pending_cr = false;
                if (byte == '\n') continue;
            }
            if (byte == '\r') {
                try self.processLine(self.line.items, events);
                self.line.clearRetainingCapacity();
                self.pending_cr = true;
                continue;
            }
            if (byte == '\n') {
                try self.processLine(self.line.items, events);
                self.line.clearRetainingCapacity();
                continue;
            }
            if (self.line.items.len >= self.max_event_bytes) {
                return error.SseEventTooLarge;
            }
            try self.line.append(self.alloc, byte);
        }
    }

    pub fn finish(self: *Parser) !void {
        if (self.line.items.len != 0 or self.hasPendingEvent()) {
            return error.BrokenSseStream;
        }
    }

    fn processLine(
        self: *Parser,
        line: []const u8,
        events: *std.ArrayList(Event),
    ) !void {
        if (line.len == 0) {
            if (!self.hasPendingEvent()) return;
            self.event_count = std.math.add(usize, self.event_count, 1) catch
                return error.TooManySseEvents;
            if (self.max_events != 0 and self.event_count > self.max_events) {
                return error.TooManySseEvents;
            }

            const kind = if (self.saw_kind)
                try self.kind.toOwnedSlice(self.alloc)
            else
                null;
            errdefer if (kind) |value| mem_utils.free(self.alloc, value);
            const data = if (self.saw_data)
                try self.data.toOwnedSlice(self.alloc)
            else
                try mem_utils.dupe(self.alloc, "");
            errdefer mem_utils.free(self.alloc, data);
            const id = if (self.saw_id)
                try self.id.toOwnedSlice(self.alloc)
            else
                null;
            errdefer if (id) |value| mem_utils.free(self.alloc, value);
            const event = Event{
                .kind = kind,
                .data = data,
                .id = id,
                .retry_ms = self.retry_ms,
            };
            try events.append(self.alloc, event);
            self.resetEvent();
            return;
        }
        if (line[0] == ':') return;

        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const field = line[0..colon];
        var value = if (colon < line.len) line[colon + 1 ..] else "";
        if (value.len > 0 and value[0] == ' ') value = value[1..];

        if (std.mem.eql(u8, field, "data")) {
            const separator_len: usize = if (self.saw_data) 1 else 0;
            const next_len = std.math.add(
                usize,
                self.data.items.len,
                separator_len + value.len,
            ) catch return error.SseEventTooLarge;
            if (next_len > self.max_event_bytes) return error.SseEventTooLarge;
            if (separator_len == 1) try self.data.append(self.alloc, '\n');
            try self.data.appendSlice(self.alloc, value);
            if (self.mode == .full or value.len > 0) self.saw_data = true;
            return;
        }
        if (self.mode == .data_only) return;
        if (std.mem.eql(u8, field, "event")) {
            try self.replaceField(&self.kind, value);
            self.saw_kind = true;
            return;
        }
        if (std.mem.eql(u8, field, "id")) {
            if (std.mem.findScalar(u8, value, 0) != null) return;
            try self.replaceField(&self.id, value);
            self.saw_id = true;
            return;
        }
        if (std.mem.eql(u8, field, "retry")) {
            const parsed = std.fmt.parseInt(u32, value, 10) catch return;
            self.retry_ms = @min(parsed, max_retry_ms);
            self.saw_retry = true;
        }
    }

    fn replaceField(
        self: *Parser,
        target: *std.ArrayList(u8),
        value: []const u8,
    ) !void {
        target.clearRetainingCapacity();
        try target.appendSlice(self.alloc, value);
    }

    fn hasPendingEvent(self: *const Parser) bool {
        return self.saw_data or self.saw_kind or self.saw_id or self.saw_retry;
    }

    fn resetEvent(self: *Parser) void {
        self.data.clearRetainingCapacity();
        self.kind.clearRetainingCapacity();
        self.id.clearRetainingCapacity();
        self.retry_ms = null;
        self.saw_data = false;
        self.saw_kind = false;
        self.saw_id = false;
        self.saw_retry = false;
    }

    pub fn setMaxEventBytes(self: *Parser, value: usize) void {
        self.max_event_bytes = value;
    }
};

fn deinitEvents(alloc: Allocator, events: *std.ArrayList(Event)) void {
    for (events.items) |*event| event.deinit(alloc);
    events.deinit(alloc);
}

test "SSE parser preserves event data id and bounded retry" {
    const alloc = std.testing.allocator;
    var parser = Parser.init(alloc, .full, 1024, 256, 4);
    defer parser.deinit();
    var events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &events);

    try parser.feed(
        "event: message\r\ndata: one\ndata: two\nid: event-7\nretry: 90000\n\n",
        &events,
    );
    try parser.finish();

    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings("message", events.items[0].kind.?);
    try std.testing.expectEqualStrings("one\ntwo", events.items[0].data);
    try std.testing.expectEqualStrings("event-7", events.items[0].id.?);
    try std.testing.expectEqual(max_retry_ms, events.items[0].retry_ms.?);
}

fn expectDelimiterSplits(mode: Mode, payload: []const u8) !void {
    const alloc = std.testing.allocator;
    for (0..payload.len + 1) |split| {
        errdefer std.debug.print("mode={t} split={d} payload={f}\n", .{
            mode,
            split,
            std.zig.fmtString(payload),
        });
        var parser = Parser.init(alloc, mode, payload.len, 64, 1);
        defer parser.deinit();
        var events: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &events);
        try parser.feed(payload[0..split], &events);
        try parser.feed(payload[split..], &events);
        try parser.finish();
        try std.testing.expectEqual(@as(usize, 1), events.items.len);
        try std.testing.expectEqualStrings("one\ntwo", events.items[0].data);
        switch (mode) {
            .full => {
                try std.testing.expectEqualStrings("message", events.items[0].kind.?);
                try std.testing.expectEqualStrings("event-1", events.items[0].id.?);
            },
            .data_only => {
                try std.testing.expect(events.items[0].kind == null);
                try std.testing.expect(events.items[0].id == null);
            },
        }
    }
}

test "SSE parser accepts CR LF and CRLF across every chunk split" {
    for ([_][]const u8{
        "event: message\ndata: one\ndata: two\nid: event-1\n\n",
        "event: message\rdata: one\rdata: two\rid: event-1\r\r",
        "event: message\r\ndata: one\r\ndata: two\r\nid: event-1\r\n\r\n",
        "event: message\r\ndata: one\rdata: two\r\nid: event-1\r\r\n",
    }) |payload| {
        try expectDelimiterSplits(.full, payload);
        try expectDelimiterSplits(.data_only, payload);
    }
}

fn fuzzParser(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input_buffer: [1024]u8 = undefined;
    const input_len: usize = @intCast(smith.slice(&input_buffer));
    const input = input_buffer[0..input_len];
    const split = input.len / 2;

    for ([_]Mode{ .data_only, .full }) |mode| {
        var parser = Parser.init(alloc, mode, input_buffer.len, 256, 16);
        defer parser.deinit();
        var events: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &events);
        parser.feed(input[0..split], &events) catch continue;
        parser.feed(input[split..], &events) catch continue;
        parser.finish() catch continue;
    }
}

test "SSE parser handles fuzzed event bytes" {
    try std.testing.fuzz({}, fuzzParser, .{
        .corpus = &.{
            "",
            "\n",
            "\r",
            "data: {}\n\n",
            "data: {}\r\r",
            "data: one\r\ndata: two\r\n\r\n",
            "data: one\r\ndata: two\r\r\n",
            "\xff\x00\r\r",
            "id:\ndata:\n\n",
        },
    });
}

fn checkCompleteEventAllocationFailures(alloc: Allocator) !void {
    var parser = Parser.init(alloc, .full, 1024, 256, 4);
    defer parser.deinit();
    var events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &events);

    try parser.feed("event: message\ndata: payload\nid: event-1\n\n", &events);
}

test "SSE parser releases complete event fields across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkCompleteEventAllocationFailures,
        .{},
    );
}

test "SSE parser emits empty priming events only in full mode" {
    const alloc = std.testing.allocator;
    const input = "id:\ndata:\n\nevent: ping\nretry: 5\n\ndata:\ndata: x\n\n";

    var full = Parser.init(alloc, .full, 256, 64, 3);
    defer full.deinit();
    var full_events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &full_events);
    try full.feed(input, &full_events);
    try full.finish();
    try std.testing.expectEqual(@as(usize, 3), full_events.items.len);
    try std.testing.expectEqualStrings("", full_events.items[0].data);
    try std.testing.expectEqualStrings("", full_events.items[0].id.?);
    try std.testing.expectEqualStrings("ping", full_events.items[1].kind.?);
    try std.testing.expectEqual(@as(?u32, 5), full_events.items[1].retry_ms);
    try std.testing.expectEqualStrings("\nx", full_events.items[2].data);

    // One allowed event proves the empty ones were neither emitted nor counted.
    var data_only = Parser.init(alloc, .data_only, 256, 64, 1);
    defer data_only.deinit();
    var data_events: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &data_events);
    try data_only.feed(input ++ "id: trailing\n", &data_events);
    try data_only.finish();
    try std.testing.expectEqual(@as(usize, 1), data_events.items.len);
    try std.testing.expectEqualStrings("x", data_events.items[0].data);
}

test "SSE parser rejects partial and over-limit streams" {
    const alloc = std.testing.allocator;
    for ([_]Mode{ .data_only, .full }) |mode| {
        var partial = Parser.init(alloc, mode, 64, 32, 1);
        defer partial.deinit();
        var partial_events: std.ArrayList(Event) = .empty;
        defer partial_events.deinit(alloc);
        try partial.feed("data: unfinished", &partial_events);
        try std.testing.expectError(error.BrokenSseStream, partial.finish());
    }

    const cases = [_]struct {
        max_total: usize,
        max_event: usize,
        max_events: usize,
        input: []const u8,
        expected: anyerror,
    }{
        .{ .max_total = 8, .max_event = 8, .max_events = 1, .input = "data: too long\n\n", .expected = error.ResponseTooLarge },
        .{ .max_total = 0, .max_event = 8, .max_events = 0, .input = "data: 0123456789\n\n", .expected = error.SseEventTooLarge },
        .{ .max_total = 0, .max_event = 64, .max_events = 1, .input = "data: a\n\ndata: b\n\n", .expected = error.TooManySseEvents },
    };
    for (cases) |case| {
        var parser = Parser.init(alloc, .full, case.max_total, case.max_event, case.max_events);
        defer parser.deinit();
        var events: std.ArrayList(Event) = .empty;
        defer deinitEvents(alloc, &events);
        try std.testing.expectError(case.expected, parser.feed(case.input, &events));
    }
}
