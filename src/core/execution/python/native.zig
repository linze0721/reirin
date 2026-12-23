const std = @import("std");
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
const Reply = extern struct { ptr: [*]const u8, len: usize };
extern fn reirin_py_new(cancelled: *const fn (?*anyopaque) callconv(.c) c_int, request: *const fn (?*anyopaque, *const View, *[*]const Reply) callconv(.c) c_int, opaque_ctx: ?*anyopaque) ?*anyopaque;
extern fn reirin_py_start(handle: *anyopaque, stack_top: *u8, prelude: [*]const u8, prelude_len: usize) c_int;
extern fn reirin_py_begin(handle: *anyopaque, source: [*]const u8, len: usize, inputs_json: ?[*]const u8, inputs_len: usize) c_int;
extern fn reirin_py_lost(handle: *anyopaque) c_int;
extern fn reirin_py_run(handle: *anyopaque, view: *View) c_int;
extern fn reirin_py_free(handle: *anyopaque) void;

// MicroPython enforces a 512 KiB C stack limit via mp_cstack_init_with_top;
// 1 MiB provides 512 KiB of headroom for host/Zig frames and TLS overhead.
const worker_stack_size = 1024 * 1024;

const State = struct {
    allocator: std.mem.Allocator,
    io_backend: std.Io.Threaded = .init_single_threaded,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    phase: enum { starting, idle, ready, running, pending, resumed, done, stopped } = .starting,
    kernel_lost: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
    cancel_flag: ?*std.atomic.Value(bool),
    thread: ?std.Thread = null,
    engine: *anyopaque,
    view: View = undefined,
    status: c_int = 2,
    reply_bufs: [contract.limits.batch_calls]?[]u8 = @splat(null),
    replies: [contract.limits.batch_calls]Reply = undefined,
    pending: [contract.limits.batch_calls]contract.ToolRequest = undefined,
};

fn freeReplyBufs(state: *State) void {
    for (&state.reply_bufs) |*slot| {
        if (slot.*) |buf| {
            state.allocator.free(buf);
            slot.* = null;
        }
    }
}

fn cancelled(opaque_ctx: ?*anyopaque) callconv(.c) c_int {
    const state: *State = @ptrCast(@alignCast(opaque_ctx.?));
    if (state.stop.load(.acquire)) return 1;
    return if (state.cancel_flag) |flag| @intFromBool(flag.load(.acquire)) else 0;
}

fn request(opaque_ctx: ?*anyopaque, view: *const View, reply: *[*]const Reply) callconv(.c) c_int {
    const state: *State = @ptrCast(@alignCast(opaque_ctx.?));
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.stop.load(.acquire)) return 0;
    state.view = view.*;
    state.phase = .pending;
    state.changed.broadcast(io);
    while (state.phase == .pending or state.phase == .resumed) state.changed.waitUncancelable(io, &state.mutex);
    if (cancelled(state) != 0) return 0;
    reply.* = &state.replies;
    return 1;
}

fn worker(state: *State) void {
    var stack_anchor: u8 = 0;
    const prelude = @embedFile("llm.py");
    const initialized = reirin_py_start(state.engine, &stack_anchor, prelude, prelude.len) != 0;
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    state.kernel_lost = !initialized;
    state.phase = .idle;
    state.changed.broadcast(io);
    if (!initialized) return;
    while (!state.stop.load(.acquire)) {
        while (state.phase != .running and !state.stop.load(.acquire)) state.changed.waitUncancelable(io, &state.mutex);
        if (state.stop.load(.acquire)) break;
        state.mutex.unlock(io);
        var view: View = undefined;
        const status = reirin_py_run(state.engine, &view);
        state.mutex.lockUncancelable(io);
        state.view = view;
        state.status = status;
        state.kernel_lost = reirin_py_lost(state.engine) != 0;
        state.phase = .done;
        state.changed.broadcast(io);
    }
}

pub fn init(allocator: std.mem.Allocator, cancel_flag: ?*std.atomic.Value(bool)) !*anyopaque {
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .cancel_flag = cancel_flag, .engine = undefined };
    state.engine = reirin_py_new(cancelled, request, state) orelse return error.OutOfMemory;
    errdefer reirin_py_free(state.engine);
    state.thread = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, worker, .{state});
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    while (state.phase == .starting) state.changed.waitUncancelable(io, &state.mutex);
    state.mutex.unlock(io);
    if (state.kernel_lost) {
        state.thread.?.join();
        return error.OutOfMemory;
    }
    return state;
}

pub fn begin(handle: *anyopaque, source: []const u8, inputs_json: ?[]const u8) !void {
    const state: *State = @ptrCast(@alignCast(handle));
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.phase != .idle and state.phase != .done) return error.Busy;
    if (state.kernel_lost) return error.KernelLost;
    if (source.len > contract.limits.source_bytes) return error.SourceLimit;
    const ptr: ?[*]const u8 = if (inputs_json) |bytes| bytes.ptr else null;
    const len: usize = if (inputs_json) |bytes| bytes.len else 0;
    if (len > contract.limits.result_bytes) return error.ResultLimit;
    freeReplyBufs(state);
    if (reirin_py_begin(state.engine, source.ptr, source.len, ptr, len) != 0) return error.OutOfMemory;
    state.phase = .ready;
}

pub fn lost(handle: *anyopaque) bool {
    const state: *State = @ptrCast(@alignCast(handle));
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    return state.kernel_lost;
}

pub fn poll(handle: *anyopaque) contract.Poll {
    const state: *State = @ptrCast(@alignCast(handle));
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.phase == .idle) return .{ .failed = .{ .message = "No Python action started", .logs = "" } };
    if (state.phase == .ready or state.phase == .resumed) {
        state.phase = .running;
        state.changed.broadcast(io);
    }
    if (state.phase == .pending and cancelled(state) != 0) {
        state.phase = .running;
        state.changed.broadcast(io);
    }
    while (state.phase == .running) state.changed.waitUncancelable(io, &state.mutex);
    freeReplyBufs(state);
    const view = state.view;
    if (state.phase == .pending) {
        for (view.requests[0..view.request_count], 0..) |item, i| {
            state.pending[i] = .{ .name = item.name[0..item.name_len], .args_json = item.args[0..item.args_len] };
        }
        return .{ .pending = state.pending[0..view.request_count] };
    }
    return if (state.status == 1)
        .{ .finished = .{ .observation = view.observation[0..view.observation_len], .logs = view.logs[0..view.logs_len] } }
    else
        .{ .failed = .{ .message = view.message[0..view.message_len], .logs = view.logs[0..view.logs_len] } };
}

fn validate_json(value: std.json.Value, depth: usize) error{Invalid}!void {
    if (depth >= 64) return error.Invalid;
    switch (value) {
        .number_string => |number| {
            if (std.mem.indexOfAny(u8, number, ".eE") != null) {
                const float = std.fmt.parseFloat(f64, number) catch return error.Invalid;
                if (!std.math.isFinite(float)) return error.Invalid;
            }
        },
        .array => |array| for (array.items) |item| try validate_json(item, depth + 1),
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| try validate_json(entry.value_ptr.*, depth + 1);
        },
        else => {},
    }
}

/// Validate a host JSON object for the private VM decoder. Canonical UTF-8
/// joins JSON surrogate pairs; numeric lexemes remain untouched, including
/// arbitrary-precision integers. Caller owns the returned slice.
fn canonical_object(allocator: std.mem.Allocator, json: []const u8) error{ Invalid, Limit, OutOfMemory }![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.Invalid;
    try validate_json(parsed.value, 0);
    const out = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
    if (out.len > contract.limits.result_bytes) {
        allocator.free(out);
        return error.Limit;
    }
    return out;
}

pub fn resume_call(handle: *anyopaque, envelopes_json: []const []const u8) !void {
    const state: *State = @ptrCast(@alignCast(handle));
    const io = state.io_backend.io();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (state.phase != .pending) return error.NoPendingToolCall;
    if (envelopes_json.len != state.view.request_count) return error.InvalidEnvelope;
    var staged: [contract.limits.batch_calls]?[]u8 = @splat(null);
    errdefer for (&staged) |*slot| {
        if (slot.*) |buf| {
            state.allocator.free(buf);
            slot.* = null;
        }
    };
    var replies: [contract.limits.batch_calls]Reply = undefined;
    for (envelopes_json, 0..) |json, i| {
        if (json.len > contract.limits.result_bytes) return error.ResultLimit;
        const reply = canonical_object(state.allocator, json) catch |err| return switch (err) {
            error.Invalid => error.InvalidEnvelope,
            error.Limit => error.ResultLimit,
            error.OutOfMemory => error.OutOfMemory,
        };
        staged[i] = reply;
        replies[i] = .{ .ptr = reply.ptr, .len = reply.len };
    }
    freeReplyBufs(state);
    for (0..envelopes_json.len) |i| {
        state.reply_bufs[i] = staged[i];
        state.replies[i] = replies[i];
    }
    state.phase = .resumed;
}

pub fn deinit(handle: *anyopaque) void {
    const state: *State = @ptrCast(@alignCast(handle));
    const io = state.io_backend.io();
    state.stop.store(true, .release);
    state.mutex.lockUncancelable(io);
    state.phase = .stopped;
    state.changed.broadcast(io);
    state.mutex.unlock(io);
    if (state.thread) |thread| thread.join();
    freeReplyBufs(state);
    reirin_py_free(state.engine);
    state.allocator.destroy(state);
}

test "python cancellation interrupts active computation from another thread" {
    const Harness = struct {
        state: *State = undefined,
        loop_check: std.Io.Event = .unset,
        cancel_stored: std.Io.Event = .unset,
        resumed: bool = false,
        checks_after_resume: usize = 0,

        fn check_cancel(opaque_ctx: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(opaque_ctx.?));
            if (self.resumed) {
                self.checks_after_resume += 1;
                // The bridge checks once after the tool reply; subsequent
                // checks execute the loop. Hold one until cancellation is
                // stored so neither compute budget races thread scheduling.
                if (self.checks_after_resume == 32) {
                    self.loop_check.set(std.testing.io);
                    self.cancel_stored.waitUncancelable(std.testing.io);
                }
            }
            return cancelled(self.state);
        }

        fn request_tool(opaque_ctx: ?*anyopaque, view: *const View, reply: *[*]const Reply) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(opaque_ctx.?));
            const accepted = request(self.state, view, reply);
            self.resumed = accepted != 0;
            return accepted;
        }

        fn run_cancel(self: *@This()) void {
            self.loop_check.waitUncancelable(std.testing.io);
            self.state.cancel_flag.?.store(true, .release);
            self.cancel_stored.set(std.testing.io);
        }
    };
    const source: []const u8 =
        \\print("active")
        \\tools.call("start", {})["ok"]
        \\while True:
        \\    pass
    ;
    var flag = std.atomic.Value(bool).init(false);
    var harness: Harness = .{};
    // Wrap the existing C callback boundary only in this test. Poll, resume,
    // the worker, and the atomic cancellation read use their real paths.
    var runner: contract.Kernel = runner: {
        const state = try std.testing.allocator.create(State);
        errdefer std.testing.allocator.destroy(state);
        state.* = .{ .allocator = std.testing.allocator, .cancel_flag = &flag, .engine = undefined };
        harness.state = state;
        state.engine = reirin_py_new(Harness.check_cancel, Harness.request_tool, &harness) orelse return error.OutOfMemory;
        errdefer reirin_py_free(state.engine);
        state.thread = try std.Thread.spawn(.{ .stack_size = worker_stack_size }, worker, .{state});
        const io = state.io_backend.io();
        state.mutex.lockUncancelable(io);
        while (state.phase == .starting) state.changed.waitUncancelable(io, &state.mutex);
        state.mutex.unlock(io);
        try std.testing.expect(!state.kernel_lost);
        break :runner .{ .handle = state };
    };
    defer runner.deinit();
    try runner.begin(std.testing.allocator, source);
    const pending = runner.poll();
    try std.testing.expect(pending == .pending);
    try std.testing.expectEqualStrings("start", pending.pending[0].name);
    const thread = try std.Thread.spawn(.{}, Harness.run_cancel, .{&harness});
    defer {
        // Release the cancelling thread even if evaluation fails before the
        // loop rendezvous, so a regression fails rather than hanging join.
        harness.loop_check.set(std.testing.io);
        thread.join();
    }
    try runner.@"resume"(&.{"{\"ok\":true}"});
    const result = runner.poll();
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Python action cancelled", result.failed.message);
    try std.testing.expectEqualStrings("active\n", result.failed.logs);
    try std.testing.expectEqual(@as(usize, 32), harness.checks_after_resume);
    try std.testing.expect(runner.poll() == .failed);
}
