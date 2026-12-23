//! Allocator-explicit outbound line ownership, shared by threaded and cooperative
//! transports. Preparation reserves and copies before an authoritative state
//! change; commit only publishes the owned line. This module never performs
//! transport I/O or holds the queue mutex while a writer uses frame bytes.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");

/// Default per-connection retained-payload budget: 32 MiB. Framing and node
/// metadata are not payload; an empty line consumes one budget byte so that the
/// number of nodes is bounded too. Transports append their own framing.
pub const default_max_bytes: usize = 32 * 1024 * 1024;

const Node = struct {
    next: ?*Node = null,
    len: usize,
};

/// A single-owned line, valid until finish on the originating Queue. Do not copy
/// ownership, change the slice, or finish twice. Closing does not invalidate a
/// frame already owned by the writer.
pub const Frame = struct {
    bytes: []const u8,
    node: *Node,
};

/// Caller-owned, unpublished line. Exactly one commit or discard must consume
/// this token on its originating Queue, before that Queue is deinitialized.
pub const Prepared = opaque {};

/// Multiple producers, one consumer. Use next for a dedicated writer, or tryNext
/// for a cooperative consumer; do not run multiple consumers concurrently.
///
/// Retained bytes include prepared reservations, queued lines, and active frames.
/// Allocation/copying/freeing happen outside the queue mutex. A separate mutex
/// serializes this queue's allocator calls, so its allocator need not itself be
/// thread-safe unless other users also access that allocator concurrently.
/// Once used, the Queue must remain at a stable address until deinit.
pub const Queue = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    mutex: std.Io.Mutex = .init,
    allocator_mutex: std.Io.Mutex = .init,
    wake: std.Io.Event = .unset,
    head: ?*Node = null,
    tail: ?*Node = null,
    retained_bytes: usize = 0,
    closed: bool = false,

    pub fn init(alloc: std.mem.Allocator, max_bytes: usize) Queue {
        return .{ .alloc = alloc, .max_bytes = max_bytes };
    }

    /// Enqueues one copied line without waiting for the consumer or doing I/O.
    /// Overflow leaves the queue open; the transport owns slow-consumer closure.
    pub fn push(self: *Queue, line: []const u8) error{ Closed, Overflow, OutOfMemory }!void {
        const prepared = try self.prepare(line);
        if (!self.commit(prepared)) return error.Closed;
    }

    /// Reserves capacity and copies line once into its owning node's allocation,
    /// without making it visible to the writer. Failure leaves no reservation.
    /// The caller must consume the token with commit or discard, even if closed.
    pub fn prepare(self: *Queue, line: []const u8) error{ Closed, Overflow, OutOfMemory }!*Prepared {
        const io = io_mod.getIo();
        const charge = budgetBytes(line.len);
        const allocation_len = std.math.add(usize, @sizeOf(Node), line.len) catch return error.Overflow;
        self.mutex.lockUncancelable(io);
        if (self.closed) {
            self.mutex.unlock(io);
            return error.Closed;
        }
        if (charge > self.max_bytes - self.retained_bytes) {
            self.mutex.unlock(io);
            return error.Overflow;
        }
        self.retained_bytes += charge;
        self.mutex.unlock(io);

        self.allocator_mutex.lockUncancelable(io);
        const allocation = self.alloc.alignedAlloc(u8, .of(Node), allocation_len);
        self.allocator_mutex.unlock(io);
        const storage = allocation catch {
            self.releaseBytes(charge);
            return error.OutOfMemory;
        };
        const node: *Node = @ptrCast(storage.ptr);
        node.* = .{ .len = line.len };
        @memcpy(storage[@sizeOf(Node)..], line);

        self.mutex.lockUncancelable(io);
        if (self.closed) {
            self.mutex.unlock(io);
            self.releaseNode(node);
            return error.Closed;
        }
        self.mutex.unlock(io);
        return @ptrCast(node);
    }

    /// Consumes a prepared line without allocation or transport I/O. Publication
    /// order is commit order, not preparation order. False means closure won the
    /// race: the line is discarded and its capacity released instead.
    pub fn commit(self: *Queue, prepared: *Prepared) bool {
        const io = io_mod.getIo();
        const node: *Node = @ptrCast(@alignCast(prepared));
        self.mutex.lockUncancelable(io);
        if (self.closed) {
            self.mutex.unlock(io);
            self.releaseNode(node);
            return false;
        }
        if (self.tail) |tail| tail.next = node else self.head = node;
        self.tail = node;
        self.wake.set(io);
        self.mutex.unlock(io);
        return true;
    }

    /// Consumes an unpublished line and releases its allocation and reservation.
    pub fn discard(self: *Queue, prepared: *Prepared) void {
        self.releaseNode(@ptrCast(@alignCast(prepared)));
    }

    /// Blocks until a frame is queued or the closed queue is drained. The caller
    /// owns a returned frame and must finish it, including after a failed write.
    pub fn next(self: *Queue) ?Frame {
        const io = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(io);
            if (self.takeLocked()) |frame| {
                self.mutex.unlock(io);
                return frame;
            }
            if (self.closed) {
                self.mutex.unlock(io);
                return null;
            }
            // The sole consumer resets only after its previous wait returned.
            // Reset under the queue lock so push/close cannot lose a wakeup.
            self.wake.reset();
            self.mutex.unlock(io);
            self.wake.waitUncancelable(io);
        }
    }

    /// Attempts one dequeue without waiting for an item or closure. Null can
    /// mean an open, empty queue; cooperative transports must poll again later.
    pub fn tryNext(self: *Queue) ?Frame {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.takeLocked();
    }

    /// Releases the writer's frame allocation and returns its budget capacity.
    pub fn finish(self: *Queue, frame: Frame) void {
        self.releaseNode(frame.node);
    }

    /// Rejects future pushes and wakes the writer. With discard=false, next may
    /// drain already-queued lines; discard=true releases queued lines instead.
    /// A later close(true) may discard a previously graceful close's remainder.
    /// Caller-owned prepared tokens remain valid and charged until consumed;
    /// preparations racing allocation with close roll back their reservations.
    pub fn close(self: *Queue, discard_queued: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.closed = true;
        var discarded: ?*Node = null;
        if (discard_queued) {
            discarded = self.head;
            self.head = null;
            self.tail = null;
        }
        self.wake.set(io);
        self.mutex.unlock(io);
        while (discarded) |node| {
            discarded = node.next;
            self.releaseNode(node);
        }
    }

    /// Charged retained payload, including prepared tokens and active writer
    /// frames, for slow-consumer diagnostics. Empty lines charge one byte.
    pub fn queuedBytes(self: *Queue) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.retained_bytes;
    }

    /// Call only after all producers/consumers have joined, every prepared token
    /// is consumed, and every active frame is finished. Discards queued frames.
    pub fn deinit(self: *Queue) void {
        self.close(true);
        std.debug.assert(self.queuedBytes() == 0);
        self.* = undefined;
    }

    fn takeLocked(self: *Queue) ?Frame {
        const node = self.head orelse return null;
        self.head = node.next;
        if (self.head == null) self.tail = null;
        const storage: [*]const u8 = @ptrCast(node);
        return .{ .bytes = storage[@sizeOf(Node)..][0..node.len], .node = node };
    }

    fn releaseNode(self: *Queue, node: *Node) void {
        const io = io_mod.getIo();
        const charge = budgetBytes(node.len);
        const allocation_len = @sizeOf(Node) + node.len;
        const storage: [*]align(@alignOf(Node)) u8 = @ptrCast(node);
        self.allocator_mutex.lockUncancelable(io);
        self.alloc.free(storage[0..allocation_len]);
        self.allocator_mutex.unlock(io);
        self.releaseBytes(charge);
    }

    fn releaseBytes(self: *Queue, count: usize) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.retained_bytes -= count;
        self.mutex.unlock(io);
    }
};

fn budgetBytes(len: usize) usize {
    return @max(len, 1);
}

test "outbound FIFO copies borrowed lines and preserves FIFO order" {
    var queue = Queue.init(std.testing.allocator, default_max_bytes);
    defer queue.deinit();
    try std.testing.expect(queue.tryNext() == null);
    var first = "first".*;
    try queue.push(&first);
    @memset(&first, 'x');
    try queue.push("second");
    try queue.push("third");
    queue.close(false);
    for ([_][]const u8{ "first", "second", "third" }) |expected| {
        const frame = queue.next() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqualStrings(expected, frame.bytes);
    }
    try std.testing.expect(queue.next() == null);
    try std.testing.expect(queue.tryNext() == null);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try std.testing.expectError(error.Closed, queue.push("after close"));
}

test "outbound FIFO bounds retained payload including a checked-out frame" {
    var queue = Queue.init(std.testing.allocator, 5);
    defer queue.deinit();
    try queue.push("abc");
    try std.testing.expectError(error.Overflow, queue.push("def"));
    try std.testing.expectEqual(@as(usize, 3), queue.queuedBytes());
    {
        const frame = queue.tryNext() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqualStrings("abc", frame.bytes);
        try std.testing.expect(queue.tryNext() == null);
        try std.testing.expectEqual(@as(usize, 3), queue.queuedBytes());
        try std.testing.expectError(error.Overflow, queue.push("def"));
        try queue.push("de");
        try std.testing.expectEqual(@as(usize, 5), queue.queuedBytes());
    }
    try std.testing.expectEqual(@as(usize, 2), queue.queuedBytes());
    try queue.push("xyz");
    queue.close(false);
    for ([_][]const u8{ "de", "xyz" }) |expected| {
        const frame = queue.next() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqualStrings(expected, frame.bytes);
    }
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try std.testing.expect(queue.next() == null);
}

test "outbound FIFO bounds empty lines and rejects a zero-byte budget" {
    var zero = Queue.init(std.testing.allocator, 0);
    defer zero.deinit();
    try std.testing.expectError(error.Overflow, zero.push(""));
    try std.testing.expectError(error.Overflow, zero.push("x"));
    try std.testing.expect(zero.tryNext() == null);
    zero.close(false);
    try std.testing.expect(zero.next() == null);

    var queue = Queue.init(std.testing.allocator, 1);
    defer queue.deinit();
    try queue.push("");
    try std.testing.expectEqual(@as(usize, 1), queue.queuedBytes());
    try std.testing.expectError(error.Overflow, queue.push(""));
    {
        const frame = queue.tryNext() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqual(@as(usize, 0), frame.bytes.len);
    }
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try queue.push("x");
}

test "outbound FIFO preparation allocates once and commit or discard never allocate" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var queue = Queue.init(failing.allocator(), 4);
    defer queue.deinit();
    try std.testing.expectError(error.OutOfMemory, queue.prepare("line"));
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try std.testing.expect(queue.tryNext() == null);
    failing.fail_index = std.math.maxInt(usize);
    const prepared = try queue.prepare("line");
    failing.fail_index = failing.alloc_index;
    failing.has_induced_failure = false;
    const committed = queue.commit(prepared);
    try std.testing.expect(committed);
    try std.testing.expect(!failing.has_induced_failure);
    {
        const frame = queue.next() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqualStrings("line", frame.bytes);
        try std.testing.expectEqual(@as(usize, 1), failing.allocations);
    }
    try std.testing.expectEqual(@as(usize, 1), failing.deallocations);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    failing.fail_index = std.math.maxInt(usize);
    const discarded = try queue.prepare("drop");
    failing.fail_index = failing.alloc_index;
    queue.discard(discarded);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 2), failing.allocations);
    try std.testing.expectEqual(@as(usize, 2), failing.deallocations);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
}

test "outbound FIFO discard preserves writer ownership and can replace graceful close" {
    var queue = Queue.init(std.testing.allocator, 12);
    defer queue.deinit();
    try queue.push("active");
    try queue.push("queued");
    {
        const frame = queue.next() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        queue.close(false);
        queue.close(true);
        queue.close(false);
        queue.close(true);
        try std.testing.expectEqualStrings("active", frame.bytes);
        try std.testing.expectEqual(@as(usize, 6), queue.queuedBytes());
        try std.testing.expect(queue.next() == null);
        try std.testing.expect(queue.tryNext() == null);
        try std.testing.expectError(error.Closed, queue.push("closed"));
    }
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
}

test "outbound FIFO concurrent producers retain per-producer FIFO ordering" {
    if (builtin.single_threaded) return @import("test_tier").skip(.platform_unsupported, "requires threads");
    const producer_count = 4;
    const lines_per_producer = 128;
    const Producer = struct {
        queue: *Queue,
        start: *std.Io.Event,
        id: u8,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(io_mod.getIo());
            for (0..lines_per_producer) |index| {
                const line = [2]u8{ self.id, @intCast(index) };
                self.queue.push(&line) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    const Writer = struct {
        queue: *Queue,
        counts: [producer_count]usize = @splat(0),
        invalid: bool = false,

        fn run(self: *@This()) void {
            while (self.queue.next()) |frame| {
                defer self.queue.finish(frame);
                if (frame.bytes.len != 2 or frame.bytes[0] >= producer_count) {
                    self.invalid = true;
                    continue;
                }
                const id = frame.bytes[0];
                if (frame.bytes[1] != self.counts[id]) self.invalid = true;
                self.counts[id] += 1;
            }
        }
    };
    var queue = Queue.init(std.testing.allocator, producer_count * lines_per_producer * 2);
    defer queue.deinit();
    var writer: Writer = .{ .queue = &queue };
    const writer_thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var writer_joined = false;
    defer {
        queue.close(true);
        if (!writer_joined) writer_thread.join();
    }
    var start: std.Io.Event = .unset;
    var producers: [producer_count]Producer = undefined;
    var threads: [producer_count]std.Thread = undefined;
    var started: usize = 0;
    var producers_joined = false;
    defer {
        start.set(io_mod.getIo());
        if (!producers_joined) for (threads[0..started]) |thread| thread.join();
    }
    for (&producers, &threads, 0..) |*producer, *thread, index| {
        producer.* = .{ .queue = &queue, .start = &start, .id = @intCast(index) };
        thread.* = try std.Thread.spawn(.{}, Producer.run, .{producer});
        started += 1;
    }
    start.set(io_mod.getIo());
    for (threads) |thread| thread.join();
    producers_joined = true;
    queue.close(false);
    writer_thread.join();
    writer_joined = true;
    for (producers) |producer| try std.testing.expect(producer.failure == null);
    try std.testing.expect(!writer.invalid);
    for (writer.counts) |count| try std.testing.expectEqual(@as(usize, lines_per_producer), count);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
}

test "outbound FIFO wakes an empty writer for both close policies" {
    if (builtin.single_threaded) return @import("test_tier").skip(.platform_unsupported, "requires threads");
    const Writer = struct {
        queue: *Queue,
        started: std.Io.Event = .unset,
        received: bool = false,

        fn run(self: *@This()) void {
            self.started.set(io_mod.getIo());
            if (self.queue.next()) |frame| {
                self.received = true;
                self.queue.finish(frame);
            }
        }
    };
    for ([_]bool{ false, true }) |discard| {
        var queue = Queue.init(std.testing.allocator, 8);
        defer queue.deinit();
        var writer: Writer = .{ .queue = &queue };
        const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
        writer.started.waitUncancelable(io_mod.getIo());
        queue.close(discard);
        thread.join();
        try std.testing.expect(!writer.received);
    }
}

test "outbound FIFO rolls back allocation racing either close policy" {
    if (builtin.single_threaded) return @import("test_tier").skip(.platform_unsupported, "requires threads");
    const AllocationBoundary = struct {
        child: std.mem.Allocator,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocate,
                .resize = std.mem.Allocator.noResize,
                .remap = std.mem.Allocator.noRemap,
                .free = free,
            } };
        }

        fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(io_mod.getIo());
            self.release.waitUncancelable(io_mod.getIo());
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };
    const Producer = struct {
        queue: *Queue,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            const prepared = self.queue.prepare("reserved") catch |err| {
                self.failure = err;
                return;
            };
            self.queue.discard(prepared);
        }
    };
    for ([_]bool{ false, true }) |discard| {
        var boundary: AllocationBoundary = .{ .child = std.testing.allocator };
        var queue = Queue.init(boundary.allocator(), 8);
        defer queue.deinit();
        var producer: Producer = .{ .queue = &queue };
        const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        var joined = false;
        defer {
            boundary.release.set(io_mod.getIo());
            if (!joined) thread.join();
        }
        boundary.entered.waitUncancelable(io_mod.getIo());
        try std.testing.expectEqual(@as(usize, 8), queue.queuedBytes());
        queue.close(discard);
        try std.testing.expectError(error.Closed, queue.push("x"));
        try std.testing.expect(queue.tryNext() == null);
        try std.testing.expect(queue.next() == null);
        boundary.release.set(io_mod.getIo());
        thread.join();
        joined = true;
        try std.testing.expectEqual(@as(?anyerror, error.Closed), producer.failure);
        try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    }
}

test "outbound FIFO prepared lines stay invisible and publish in commit order" {
    var queue = Queue.init(std.testing.allocator, 16);
    defer queue.deinit();
    var line = "first".*;
    var first: ?*Prepared = try queue.prepare(&line);
    defer if (first) |prepared| queue.discard(prepared);
    @memset(&line, 'x');
    var second: ?*Prepared = try queue.prepare("second");
    defer if (second) |prepared| queue.discard(prepared);
    try std.testing.expect(queue.tryNext() == null);
    try std.testing.expectEqual(@as(usize, 11), queue.queuedBytes());
    try std.testing.expectError(error.Overflow, queue.prepare("overflow"));
    const second_token = second.?;
    second = null;
    try std.testing.expect(queue.commit(second_token));
    const first_token = first.?;
    first = null;
    try std.testing.expect(queue.commit(first_token));
    try queue.push("third");
    queue.close(false);
    for ([_][]const u8{ "second", "first", "third" }) |expected| {
        const frame = queue.next() orelse return error.TestUnexpectedResult;
        defer queue.finish(frame);
        try std.testing.expectEqualStrings(expected, frame.bytes);
    }
    try std.testing.expect(queue.next() == null);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
}

test "outbound FIFO discarding preparation releases capacity without publication" {
    var queue = Queue.init(std.testing.allocator, 4);
    defer queue.deinit();
    const prepared = try queue.prepare("drop");
    queue.discard(prepared);
    try std.testing.expect(queue.tryNext() == null);
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try queue.push("live");
    const frame = queue.tryNext() orelse return error.TestUnexpectedResult;
    defer queue.finish(frame);
    try std.testing.expectEqualStrings("live", frame.bytes);
}

test "outbound FIFO close leaves prepared ownership with commit or discard caller" {
    for ([_]bool{ false, true }) |discard| {
        var queue = Queue.init(std.testing.allocator, 15);
        defer queue.deinit();
        var committed: ?*Prepared = try queue.prepare("token");
        defer if (committed) |prepared| queue.discard(prepared);
        var discarded: ?*Prepared = try queue.prepare("drop");
        defer if (discarded) |prepared| queue.discard(prepared);
        try queue.push("queued");
        queue.close(discard);
        try std.testing.expectEqual(@as(usize, if (discard) 9 else 15), queue.queuedBytes());
        try std.testing.expectError(error.Closed, queue.prepare("x"));
        const commit_token = committed.?;
        committed = null;
        try std.testing.expect(!queue.commit(commit_token));
        try std.testing.expectEqual(@as(usize, if (discard) 4 else 10), queue.queuedBytes());
        queue.discard(discarded.?);
        discarded = null;
        if (!discard) {
            const frame = queue.next() orelse return error.TestUnexpectedResult;
            defer queue.finish(frame);
            try std.testing.expectEqualStrings("queued", frame.bytes);
        }
        try std.testing.expect(queue.next() == null);
        try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    }
}

test "outbound FIFO prepared settlement races safely with graceful or discard close" {
    if (builtin.single_threaded) return @import("test_tier").skip(.platform_unsupported, "requires threads");
    const Settler = struct {
        queue: *Queue,
        prepared: *Prepared,
        start: *std.Io.Event,
        publish: bool,
        committed: bool = false,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(io_mod.getIo());
            if (self.publish) {
                self.committed = self.queue.commit(self.prepared);
            } else {
                self.queue.discard(self.prepared);
            }
        }
    };
    const Closer = struct {
        queue: *Queue,
        start: *std.Io.Event,
        discard: bool,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(io_mod.getIo());
            self.queue.close(self.discard);
        }
    };
    for ([_]bool{ false, true }) |publish| {
        for ([_]bool{ false, true }) |discard| {
            var queue = Queue.init(std.testing.allocator, 11);
            defer queue.deinit();
            var prepared: ?*Prepared = try queue.prepare("token");
            defer if (prepared) |token| queue.discard(token);
            try queue.push("queued");
            var start: std.Io.Event = .unset;
            var settler: Settler = .{ .queue = &queue, .prepared = prepared.?, .start = &start, .publish = publish };
            const settle_thread = try std.Thread.spawn(.{}, Settler.run, .{&settler});
            prepared = null;
            var settled = false;
            defer {
                start.set(io_mod.getIo());
                if (!settled) settle_thread.join();
            }
            var closer: Closer = .{ .queue = &queue, .start = &start, .discard = discard };
            const close_thread = try std.Thread.spawn(.{}, Closer.run, .{&closer});
            var closed = false;
            defer {
                start.set(io_mod.getIo());
                if (!closed) close_thread.join();
            }
            start.set(io_mod.getIo());
            settle_thread.join();
            settled = true;
            close_thread.join();
            closed = true;
            if (!discard) {
                {
                    const frame = queue.next() orelse return error.TestUnexpectedResult;
                    defer queue.finish(frame);
                    try std.testing.expectEqualStrings("queued", frame.bytes);
                }
                if (settler.committed) {
                    const frame = queue.next() orelse return error.TestUnexpectedResult;
                    defer queue.finish(frame);
                    try std.testing.expectEqualStrings("token", frame.bytes);
                }
            }
            try std.testing.expect(queue.next() == null);
            try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
        }
    }
}
