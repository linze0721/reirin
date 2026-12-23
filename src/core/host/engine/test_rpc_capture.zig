const std = @import("std");
const jsonrpc = @import("../../shared/jsonrpc.zig");

/// Captures serialized JSON-RPC frames without a file or a durable sync.
pub const Capture = struct {
    output: std.Io.Writer.Allocating,

    pub fn init(alloc: std.mem.Allocator) Capture {
        return .{ .output = .init(alloc) };
    }

    pub fn deinit(self: *Capture) void {
        self.output.deinit();
    }

    /// The capture must outlive the writer and stay at the same address.
    pub fn writer(self: *Capture) jsonrpc.Writer {
        return jsonrpc.Writer.initCallback(self, write);
    }

    pub fn written(self: *Capture) []const u8 {
        return self.output.written();
    }

    fn write(raw: ?*anyopaque, bytes: []const u8) !void {
        const self: *Capture = @ptrCast(@alignCast(raw.?));
        try self.output.writer.writeAll(bytes);
    }
};
