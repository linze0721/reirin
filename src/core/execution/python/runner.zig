//! Turn-scoped bounded Python kernel with a persistent worker and namespace.
//! Poll slices are borrowed until the next poll/resume/begin/deinit.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("kernel_types");

pub const supported = (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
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

    /// The fresh live state dict and module globals belong to this kernel.
    /// The cancellation flag must outlive it. User code runs on first poll.
    pub fn init(allocator: std.mem.Allocator, cancel_flag: ?*std.atomic.Value(bool)) !Kernel {
        if (comptime !supported) return error.Unsupported;
        return .{ .handle = try native.init(allocator, cancel_flag) };
    }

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
        if (comptime !supported) return .{ .failed = .{ .message = "Unsupported Python host", .logs = "" } };
        return native.poll(self.handle.?);
    }

    /// Invalid input leaves the entire pending batch available for retry.
    pub fn @"resume"(self: *Kernel, envelopes_json: []const []const u8) !void {
        if (comptime !supported) return error.Unsupported;
        try native.resume_call(self.handle.?, envelopes_json);
    }

    pub fn lost(self: *const Kernel) bool {
        if (comptime !supported) return true;
        return native.lost(self.handle.?);
    }

    pub fn deinit(self: *Kernel) void {
        if (comptime supported) if (self.handle) |handle| native.deinit(handle);
        self.* = .{ .handle = null };
    }
};

comptime {
    if (builtin.is_test and supported) {
        _ = @import("native.zig");
        _ = @import("tests.zig");
    }
}
