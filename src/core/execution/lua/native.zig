const std = @import("std");
const builtin = @import("builtin");
const contract = @import("runner.zig");

const ToolRequest = std.meta.Elem(@FieldType(contract.Poll, "pending"));
const Request = extern struct {
    name: [*]const u8,
    name_len: usize,
    args: [*]const u8,
    args_len: usize,
};

const View = extern struct {
    requests: [*]const Request,
    requests_len: usize,
    observation: [*]const u8,
    observation_len: usize,
    logs: [*]const u8,
    logs_len: usize,
    message: [*]const u8,
    message_len: usize,
};

extern fn reirin_lua_new(cancelled: *const fn (?*anyopaque) callconv(.c) c_int, opaque_flag: ?*anyopaque, prelude: [*]const u8, prelude_len: usize, out: *?*anyopaque) c_int;
extern fn reirin_lua_begin(handle: *anyopaque, source: [*]const u8, len: usize, inputs_json: ?[*]const u8, inputs_len: usize) c_int;
extern fn reirin_lua_lost(handle: *anyopaque) c_int;
extern fn reirin_lua_poll(handle: *anyopaque, view: *View) c_int;
extern fn reirin_lua_resume(handle: *anyopaque, json: [*]const [*]const u8, lengths: [*]const usize, count: usize) c_int;
extern fn reirin_lua_free(handle: *anyopaque) void;

pub const TestCancelObservation = if (builtin.is_test) struct {
    callbacks_remaining: usize,
    observed: std.Io.Event = .unset,
    cancel_published: std.Io.Event = .unset,
    wait_error: ?anyerror = null,

    pub threadlocal var active: ?*@This() = null;

    fn consult(self: *@This()) void {
        if (self.callbacks_remaining == 0) return;
        self.callbacks_remaining -= 1;
        if (self.callbacks_remaining != 0) return;
        self.observed.set(std.testing.io);
        self.cancel_published.waitTimeout(std.testing.io, .{
            .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        }) catch |err| {
            self.wait_error = err;
        };
    }
} else struct {};

fn cancelled(opaque_flag: ?*anyopaque) callconv(.c) c_int {
    const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(opaque_flag orelse return 0));
    if (comptime builtin.is_test) {
        if (TestCancelObservation.active) |observation| observation.consult();
    }
    return @intFromBool(flag.load(.acquire));
}

pub fn init(cancel_flag: ?*std.atomic.Value(bool)) !*anyopaque {
    var handle: ?*anyopaque = null;
    const prelude = @embedFile("llm.lua");
    return switch (reirin_lua_new(cancelled, cancel_flag, prelude, prelude.len, &handle)) {
        0 => handle.?,
        else => error.OutOfMemory,
    };
}

pub fn begin(handle: *anyopaque, source: []const u8, inputs_json: ?[]const u8) !void {
    const ptr: ?[*]const u8 = if (inputs_json) |bytes| bytes.ptr else null;
    const len: usize = if (inputs_json) |bytes| bytes.len else 0;
    return switch (reirin_lua_begin(handle, source.ptr, source.len, ptr, len)) {
        0 => {},
        1 => error.Busy,
        2 => error.SourceLimit,
        3 => error.KernelLost,
        5 => error.ResultLimit,
        else => error.OutOfMemory,
    };
}

pub fn lost(handle: *anyopaque) bool {
    return reirin_lua_lost(handle) != 0;
}

pub fn poll(handle: *anyopaque, requests: []ToolRequest) contract.Poll {
    var view: View = undefined;
    const status = reirin_lua_poll(handle, &view);
    if (status == 0) {
        for (view.requests[0..view.requests_len], requests[0..view.requests_len]) |request, *out| {
            out.* = .{ .name = request.name[0..request.name_len], .args_json = request.args[0..request.args_len] };
        }
    }
    return switch (status) {
        0 => .{ .pending = requests[0..view.requests_len] },
        1 => .{ .finished = .{ .observation = view.observation[0..view.observation_len], .logs = view.logs[0..view.logs_len] } },
        else => .{ .failed = .{ .message = view.message[0..view.message_len], .logs = view.logs[0..view.logs_len] } },
    };
}

pub fn resume_call(handle: *anyopaque, envelopes: []const []const u8) !void {
    if (envelopes.len > contract.limits.batch_calls) return error.InvalidEnvelope;
    var pointers: [contract.limits.batch_calls][*]const u8 = undefined;
    var lengths: [contract.limits.batch_calls]usize = undefined;
    for (envelopes, 0..) |envelope, i| {
        pointers[i] = envelope.ptr;
        lengths[i] = envelope.len;
    }
    return switch (reirin_lua_resume(handle, &pointers, &lengths, envelopes.len)) {
        0 => {},
        1 => error.NoPendingToolCall,
        2 => error.InvalidEnvelope,
        else => error.ResultLimit,
    };
}

pub fn deinit(handle: *anyopaque) void {
    reirin_lua_free(handle);
}
