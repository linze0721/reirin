const std = @import("std");
const io_mod = @import("../../shared/io.zig");

pub const Finish = struct {
    status: enum { done, abandoned, handover },
    summary: []const u8,
    to: ?[]const u8 = null,
    brief: ?[]const u8 = null,

    pub fn clone(self: Finish, alloc: std.mem.Allocator) !Finish {
        const summary = try alloc.dupe(u8, self.summary);
        errdefer alloc.free(summary);
        const to = if (self.to) |value| try alloc.dupe(u8, value) else null;
        errdefer if (to) |value| alloc.free(value);
        return .{
            .status = self.status,
            .summary = summary,
            .to = to,
            .brief = if (self.brief) |value| try alloc.dupe(u8, value) else null,
        };
    }

    pub fn deinit(self: Finish, alloc: std.mem.Allocator) void {
        alloc.free(self.summary);
        if (self.to) |value| alloc.free(value);
        if (self.brief) |value| alloc.free(value);
    }
};

/// Per-prompt owned capture. Read fields only after the runtime has returned;
/// finish submissions from parallel tools are serialized by the capture itself.
pub const TurnCapture = struct {
    allocator: std.mem.Allocator,
    final_text: []const u8 = "",
    steps: usize = 0,
    tool_calls: usize = 0,
    finish: ?Finish = null,
    step_limit: bool = false,
    started: bool = false,
    failed: bool = false,
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator) TurnCapture {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TurnCapture) void {
        self.reset();
    }

    /// The host must not reset while a turn or its parallel workers are live.
    pub fn reset(self: *TurnCapture) void {
        if (self.final_text.len != 0) self.allocator.free(self.final_text);
        if (self.finish) |finish| finish.deinit(self.allocator);
        self.final_text = "";
        self.steps = 0;
        self.tool_calls = 0;
        self.finish = null;
        self.step_limit = false;
        self.started = false;
        self.failed = false;
    }

    pub fn recordText(self: *TurnCapture, text: []const u8) !void {
        if (std.mem.eql(u8, self.final_text, text)) return;
        const owned = if (text.len != 0) try self.allocator.dupe(u8, text) else "";
        if (self.final_text.len != 0) self.allocator.free(self.final_text);
        self.final_text = owned;
    }

    /// First valid finish to reach this boundary wins, including parallel calls.
    /// Allocation failure leaves the finish slot available to another caller.
    pub fn submitFinish(self: *TurnCapture, finish: Finish) !bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.finish != null) return false;
        self.finish = try finish.clone(self.allocator);
        return true;
    }

    pub fn hasFinish(self: *TurnCapture) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.finish != null;
    }
};

test "turn capture owns text and keeps the first finish" {
    var capture = TurnCapture.init(std.testing.allocator);
    defer capture.deinit();
    try capture.recordText("earlier");
    try capture.recordText("last assistant text");
    try std.testing.expectEqualStrings("last assistant text", capture.final_text);
    try std.testing.expect(try capture.submitFinish(.{ .status = .done, .summary = "first" }));
    try std.testing.expect(!try capture.submitFinish(.{ .status = .abandoned, .summary = "second" }));
    try std.testing.expectEqualStrings("first", capture.finish.?.summary);
    capture.reset();
    try std.testing.expect(!capture.hasFinish());
    try std.testing.expectEqualStrings("", capture.final_text);
}
