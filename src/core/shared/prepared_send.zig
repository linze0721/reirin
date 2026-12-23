//! An already-prepared transport delivery. Adapters retain the connection and
//! reserve/copy the outbound frame before constructing this value. Neither
//! settlement path may allocate or perform transport I/O; the adapter releases
//! its retained connection reference when consuming the token.
const std = @import("std");

/// Single ownership: consume with commit or deinit; do not copy a live value.
/// A disconnected target is an explicit legitimate drop, not an allocation or
/// delivery failure. A consumed value is disconnected and safe to settle again.
pub const PreparedSend = union(enum) {
    disconnected,
    frame: struct {
        ctx: *anyopaque,
        token: *anyopaque,
        commit_fn: *const fn (ctx: *anyopaque, token: *anyopaque) void,
        discard_fn: *const fn (ctx: *anyopaque, token: *anyopaque) void,
    },

    pub fn commit(self: *PreparedSend) void {
        const prepared = self.*;
        self.* = .disconnected;
        switch (prepared) {
            .disconnected => {},
            .frame => |frame| frame.commit_fn(frame.ctx, frame.token),
        }
    }

    pub fn deinit(self: *PreparedSend) void {
        const prepared = self.*;
        self.* = .disconnected;
        switch (prepared) {
            .disconnected => {},
            .frame => |frame| frame.discard_fn(frame.ctx, frame.token),
        }
    }
};

const TestOwner = struct {
    send: ?*PreparedSend = null,
    token: u8 = 0,
    commits: usize = 0,
    discards: usize = 0,
    valid: bool = true,

    fn prepare(self: *TestOwner) PreparedSend {
        return .{ .frame = .{
            .ctx = self,
            .token = &self.token,
            .commit_fn = commit,
            .discard_fn = discard,
        } };
    }

    fn commit(raw: *anyopaque, token: *anyopaque) void {
        const self: *TestOwner = @ptrCast(@alignCast(raw));
        self.valid = self.valid and token == @as(*anyopaque, &self.token) and self.send.?.* == .disconnected;
        self.commits += 1;
        self.send.?.commit();
        self.send.?.deinit();
    }

    fn discard(raw: *anyopaque, token: *anyopaque) void {
        const self: *TestOwner = @ptrCast(@alignCast(raw));
        self.valid = self.valid and token == @as(*anyopaque, &self.token) and self.send.?.* == .disconnected;
        self.discards += 1;
        self.send.?.commit();
        self.send.?.deinit();
    }
};

test "prepared send commits once and consumes before invoking its callback" {
    var owner: TestOwner = .{};
    var send = owner.prepare();
    owner.send = &send;
    send.commit();
    send.commit();
    send.deinit();
    try std.testing.expect(send == .disconnected);
    try std.testing.expect(owner.valid);
    try std.testing.expectEqual(@as(usize, 1), owner.commits);
    try std.testing.expectEqual(@as(usize, 0), owner.discards);
}

test "prepared send deinit discards once without committing" {
    var owner: TestOwner = .{};
    var send = owner.prepare();
    owner.send = &send;
    send.deinit();
    send.deinit();
    send.commit();
    try std.testing.expect(send == .disconnected);
    try std.testing.expect(owner.valid);
    try std.testing.expectEqual(@as(usize, 0), owner.commits);
    try std.testing.expectEqual(@as(usize, 1), owner.discards);
}

test "prepared send disconnected is an explicit idempotent drop" {
    var send: PreparedSend = .disconnected;
    send.commit();
    send.deinit();
    try std.testing.expect(send == .disconnected);
}
