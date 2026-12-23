//! Turn-scoped, bounded JavaScript kernel. No tool execution lives here.
//! Poll slices are borrowed until the next poll/resume/begin/deinit. A kernel
//! stays on one thread; only the optional cancellation flag is shared.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
pub const ToolRequest = @import("kernel_types").ToolRequest;
pub const Finished = @import("kernel_types").Finished;
pub const Failed = @import("kernel_types").Failed;
pub const Poll = @import("kernel_types").Poll;
pub const limits = struct {
    pub const source_bytes = 64 * 1024;
    pub const heap_bytes = 64 * 1024 * 1024;
    pub const logs_bytes = 64 * 1024;
    pub const result_bytes = 256 * 1024;
    pub const tool_calls = 64;
    pub const batch_calls = 16;
};

const native = if (supported) @import("native.zig") else struct {};

pub const Kernel = struct {
    handle: ?*anyopaque,
    requests: [limits.batch_calls]ToolRequest = undefined,

    /// Creates a fresh namespace with empty, live state. The cancellation flag
    /// must outlive the kernel. Unsupported targets do not link the engine.
    pub fn init(allocator: std.mem.Allocator, cancel_flag: ?*std.atomic.Value(bool)) !Kernel {
        _ = allocator;
        if (comptime !supported) return error.Unsupported;
        return .{ .handle = try native.init(cancel_flag) };
    }

    /// Copies source and resets action budgets. Code starts on the first poll.
    pub fn begin(self: *Kernel, allocator: std.mem.Allocator, source: []const u8) !void {
        return self.beginWithInputs(allocator, source, null);
    }

    pub fn beginWithInputs(self: *Kernel, allocator: std.mem.Allocator, source: []const u8, inputs_json: ?[]const u8) !void {
        if (comptime !supported) return error.Unsupported;
        if (source.len > limits.source_bytes) return error.SourceLimit;
        if (inputs_json) |bytes| if (bytes.len > limits.result_bytes) return error.ResultLimit;
        const terminated = try allocator.dupeZ(u8, source);
        defer allocator.free(terminated);
        try native.begin(self.handle.?, terminated, inputs_json);
    }

    pub fn poll(self: *Kernel) Poll {
        if (comptime !supported) return .{ .failed = .{ .message = "Unsupported JavaScript host", .logs = "" } };
        return native.poll(self.handle.?, &self.requests);
    }

    /// Resolve every pending promise with its entire JSON envelope, in order.
    /// Failure/denial envelopes are data, not JS exceptions. Invalid input
    /// leaves the whole batch pending.
    pub fn @"resume"(self: *Kernel, envelopes_json: []const []const u8) !void {
        if (comptime !supported) return error.Unsupported;
        try native.resume_call(self.handle.?, envelopes_json);
    }

    pub fn lost(self: *const Kernel) bool {
        if (comptime !supported) return false;
        return native.lost(self.handle.?);
    }

    pub fn deinit(self: *Kernel) void {
        if (comptime supported) if (self.handle) |handle| native.deinit(handle);
        self.* = .{ .handle = null };
    }
};

comptime {
    if (builtin.is_test and supported) _ = @import("tests.zig");
}
