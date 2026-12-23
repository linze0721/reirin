const std = @import("std");
const builtin = @import("builtin");
const contract = @import("runner.zig");

const Request = extern struct {
    name: [*]const u8,
    name_len: usize,
    args: [*]const u8,
    args_len: usize,
};

const View = extern struct {
    requests: [*]const Request,
    request_count: usize,
    observation: [*]const u8,
    observation_len: usize,
    logs: [*]const u8,
    logs_len: usize,
    message: [*]const u8,
    message_len: usize,
};

extern fn reirin_js_new(factory: [*]const u8, factory_len: usize, cancelled: *const fn (?*anyopaque) callconv(.c) c_int, opaque_flag: ?*anyopaque, out: *?*anyopaque) c_int;
extern fn reirin_js_begin(handle: *anyopaque, source: [*]const u8, len: usize, inputs_json: ?[*]const u8, inputs_len: usize) c_int;
extern fn reirin_js_lost(handle: *anyopaque) c_int;
extern fn reirin_js_poll(handle: *anyopaque, view: *View) c_int;
extern fn reirin_js_resume(handle: *anyopaque, json: [*]const [*]const u8, lengths: [*]const usize, count: usize) c_int;
extern fn reirin_js_free(handle: *anyopaque) void;

pub const TestCancelObservation = if (builtin.is_test) struct {
    consulted: std.Io.Event = .unset,
    cancel_published: std.Io.Event = .unset,
    wait_error: ?std.Io.Event.WaitTimeoutError = null,
    callbacks: usize = 0,

    pub threadlocal var active: ?*@This() = null;

    fn observe(self: *@This()) void {
        self.callbacks += 1;
        // The tool-free infinite loop has one poll-entry check; the second
        // consultation comes from QuickJS's in-loop interrupt hook.
        if (self.callbacks != 2) return;
        self.consulted.set(std.testing.io);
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
        if (TestCancelObservation.active) |observation| observation.observe();
    }
    return @intFromBool(flag.load(.acquire));
}

pub fn init(cancel_flag: ?*std.atomic.Value(bool)) !*anyopaque {
    const factory: [:0]const u8 = @embedFile("lazy_call.js");
    var handle: ?*anyopaque = null;
    return switch (reirin_js_new(factory.ptr, factory.len, cancelled, cancel_flag, &handle)) {
        0 => handle.?,
        else => error.OutOfMemory,
    };
}

pub fn begin(handle: *anyopaque, source: [:0]const u8, inputs_json: ?[]const u8) !void {
    const ptr: ?[*]const u8 = if (inputs_json) |bytes| bytes.ptr else null;
    const len: usize = if (inputs_json) |bytes| bytes.len else 0;
    return switch (reirin_js_begin(handle, source.ptr, source.len, ptr, len)) {
        0 => {},
        1 => error.Busy,
        2 => error.SourceLimit,
        4 => error.ResultLimit,
        else => error.KernelLost,
    };
}

pub fn lost(handle: *anyopaque) bool {
    return reirin_js_lost(handle) != 0;
}

pub fn poll(handle: *anyopaque, requests: *[contract.limits.batch_calls]contract.ToolRequest) contract.Poll {
    var view: View = undefined;
    const status = reirin_js_poll(handle, &view);
    return switch (status) {
        0 => blk: {
            for (view.requests[0..view.request_count], 0..) |request, i| {
                requests[i] = .{ .name = request.name[0..request.name_len], .args_json = request.args[0..request.args_len] };
            }
            break :blk .{ .pending = requests[0..view.request_count] };
        },
        1 => .{ .finished = .{ .observation = view.observation[0..view.observation_len], .logs = view.logs[0..view.logs_len] } },
        else => .{ .failed = .{ .message = view.message[0..view.message_len], .logs = view.logs[0..view.logs_len] } },
    };
}

pub fn resume_call(handle: *anyopaque, envelopes_json: []const []const u8) !void {
    if (envelopes_json.len > contract.limits.batch_calls) return error.InvalidEnvelope;
    var pointers: [contract.limits.batch_calls][*]const u8 = undefined;
    var lengths: [contract.limits.batch_calls]usize = undefined;
    for (envelopes_json, 0..) |envelope, i| {
        pointers[i] = envelope.ptr;
        lengths[i] = envelope.len;
    }
    return switch (reirin_js_resume(handle, &pointers, &lengths, envelopes_json.len)) {
        0 => {},
        1 => error.NoPendingToolCall,
        2 => error.InvalidEnvelope,
        else => error.ResultLimit,
    };
}

pub fn deinit(handle: *anyopaque) void {
    reirin_js_free(handle);
}
