//! Test transport boundary backed by the real prepared outbound FIFO. Keep this
//! capture at a stable address and consume every token before deinitializing it.
const std = @import("std");
const outbound = @import("../shared/outbound_fifo.zig");
const PreparedSend = @import("../shared/prepared_send.zig").PreparedSend;

pub const Capture = struct {
    queue: outbound.Queue,

    pub fn init(alloc: std.mem.Allocator) Capture {
        return .{ .queue = .init(alloc, outbound.default_max_bytes) };
    }

    pub fn deinit(self: *Capture) void {
        self.queue.deinit();
    }

    pub fn send(raw: *anyopaque, line: []const u8) error{ Disconnected, OutOfMemory, WriteFailed }!void {
        var prepared = try prepare(raw, line);
        if (prepared == .disconnected) return error.Disconnected;
        prepared.commit();
    }

    pub fn prepare(raw: *anyopaque, line: []const u8) error{ Disconnected, OutOfMemory, WriteFailed }!PreparedSend {
        const self: *Capture = @ptrCast(@alignCast(raw));
        const token = self.queue.prepare(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed, error.Overflow => {
                self.queue.close(true);
                return .disconnected;
            },
        };
        return .{ .frame = .{ .ctx = self, .token = token, .commit_fn = commit, .discard_fn = discard } };
    }

    fn commit(raw: *anyopaque, token: *anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        _ = self.queue.commit(@ptrCast(@alignCast(token)));
    }

    fn discard(raw: *anyopaque, token: *anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.queue.discard(@ptrCast(@alignCast(token)));
    }

    pub fn close(raw: *anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.queue.close(true);
    }

    pub fn sessionConnection(self: *Capture, locale: @import("../i18n/i18n.zig").Locale) @import("session_host.zig").Connection {
        return .{ .id = 7, .ctx = self, .send_fn = SessionAdapter.send, .prepare_fn = SessionAdapter.prepare, .locale = locale };
    }

    pub fn nextNotification(self: *Capture, alloc: std.mem.Allocator, method: []const u8) !?std.json.Parsed(std.json.Value) {
        while (self.queue.tryNext()) |frame| {
            defer self.queue.finish(frame);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{ .allocate = .alloc_always });
            if (parsed.value.object.get("method")) |actual| {
                if (std.mem.eql(u8, actual.string, method)) return parsed;
            }
            parsed.deinit();
        }
        return null;
    }

    const SessionAdapter = struct {
        fn send(raw: ?*anyopaque, line: []const u8) !void {
            try Capture.send(raw.?, line);
        }
        fn prepare(raw: ?*anyopaque, line: []const u8) !PreparedSend {
            return Capture.prepare(raw.?, line);
        }
    };
};

test "capture preparation rolls back OOM and retains frames through consumer closure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var capture = Capture.init(failing.allocator());
    defer capture.deinit();
    try std.testing.expectError(error.OutOfMemory, Capture.prepare(&capture, "not reserved"));
    try std.testing.expectEqual(@as(usize, 0), capture.queue.queuedBytes());
    failing.fail_index = std.math.maxInt(usize);
    var first = try Capture.prepare(&capture, "first");
    defer first.deinit();
    var second = try Capture.prepare(&capture, "second");
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 11), capture.queue.queuedBytes());
    failing.fail_index = failing.alloc_index;
    Capture.close(&capture);
    try std.testing.expectEqual(@as(usize, 11), capture.queue.queuedBytes());
    first.commit();
    second.deinit();
    try std.testing.expectEqual(@as(usize, 0), capture.queue.queuedBytes());
    try std.testing.expect(capture.queue.tryNext() == null);
    var disconnected = try Capture.prepare(&capture, "closed");
    defer disconnected.deinit();
    try std.testing.expect(disconnected == .disconnected);
}
