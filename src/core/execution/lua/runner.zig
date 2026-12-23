//! Turn-scoped, bounded Lua kernel. Globals persist between action coroutines.
//! Poll slices are borrowed until the next poll/resume/begin/deinit. One kernel
//! must stay on one thread; only the optional cancellation flag is shared.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
const types = @import("kernel_types");
pub const ToolRequest = types.ToolRequest;
pub const Finished = types.Finished;
pub const Failed = types.Failed;
pub const Poll = types.Poll;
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

    /// Creates a fresh sandbox with an empty live `state` table. The cancel
    /// flag must outlive the kernel. Unsupported targets do not link Lua.
    pub fn init(allocator: std.mem.Allocator, cancel_flag: ?*std.atomic.Value(bool)) !Kernel {
        _ = allocator;
        if (comptime !supported) return error.Unsupported;
        return .{ .handle = try native.init(cancel_flag) };
    }

    /// Copies the source and resets action budgets. Code starts on first poll.
    pub fn begin(self: *Kernel, allocator: std.mem.Allocator, source: []const u8) !void {
        return self.beginWithInputs(allocator, source, null);
    }

    pub fn beginWithInputs(self: *Kernel, allocator: std.mem.Allocator, source: []const u8, inputs_json: ?[]const u8) !void {
        _ = allocator;
        if (comptime !supported) return error.Unsupported;
        if (inputs_json) |bytes| if (bytes.len > limits.result_bytes) return error.ResultLimit;
        try native.begin(self.handle.?, source, inputs_json);
    }

    pub fn poll(self: *Kernel) Poll {
        if (comptime !supported) return .{ .failed = .{ .message = "Unsupported Lua host", .logs = "" } };
        return native.poll(self.handle.?, &self.requests);
    }

    /// Envelopes match the pending batch in order. Invalid input leaves the
    /// whole batch available for retry; failure and denial envelopes are data.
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
