//! Root-only observations delivered synchronously in one bus-wide order.
//! Producers lend payload bytes until publish returns. Subscribers must copy
//! anything they retain; the bus owns only its subscription storage.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const atomic_value = @import("../mcp/atomic_value.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const otel = @import("../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

pub const EventKind = enum {
    user_message,
    turn_started,
    assistant_text,
    tool_started,
    tool_finished,
    file_committed,
    turn_finished,
};

pub const Event = struct {
    /// Assigned by Bus.publish; a producer's value is ignored.
    seq: u64 = 0,
    turn_id: u64,
    at_ms: i64,
    telemetry_ctx: otel.Context = .{},
    payload: union(EventKind) {
        user_message: struct { text: []const u8, image_count: u32 },
        turn_started: void,
        assistant_text: struct { text: []const u8 },
        tool_started: struct {
            call_id: []const u8,
            name: []const u8,
            target: []const u8,
            step_id: ?u64 = null,
        },
        tool_finished: struct { call_id: []const u8, outcome: []const u8, summary: []const u8, exit_code: ?i64 = null },
        file_committed: struct { path: []const u8, additions: u32, deletions: u32 },
        turn_finished: struct { outcome: []const u8, final_reply: []const u8 },
    },

    /// The caller owns the copy and must deinit it with the same allocator.
    pub fn clone(self: Event, alloc: Allocator) Allocator.Error!Event {
        var copy = self;
        copy.payload = switch (self.payload) {
            .user_message => |message| .{ .user_message = .{
                .text = try mem_utils.dupe(alloc, message.text),
                .image_count = message.image_count,
            } },
            .turn_started => .turn_started,
            .assistant_text => |text| .{ .assistant_text = .{
                .text = try mem_utils.dupe(alloc, text.text),
            } },
            .tool_started => |tool| blk: {
                const call_id = try mem_utils.dupe(alloc, tool.call_id);
                errdefer mem_utils.free(alloc, call_id);
                const name = try mem_utils.dupe(alloc, tool.name);
                errdefer mem_utils.free(alloc, name);
                const target = try mem_utils.dupe(alloc, tool.target);
                break :blk .{ .tool_started = .{
                    .call_id = call_id,
                    .name = name,
                    .target = target,
                    .step_id = tool.step_id,
                } };
            },
            .tool_finished => |tool| blk: {
                const call_id = try mem_utils.dupe(alloc, tool.call_id);
                errdefer mem_utils.free(alloc, call_id);
                const outcome = try mem_utils.dupe(alloc, tool.outcome);
                errdefer mem_utils.free(alloc, outcome);
                const summary = try mem_utils.dupe(alloc, tool.summary);
                break :blk .{ .tool_finished = .{
                    .call_id = call_id,
                    .outcome = outcome,
                    .summary = summary,
                    .exit_code = tool.exit_code,
                } };
            },
            .file_committed => |file| .{ .file_committed = .{
                .path = try mem_utils.dupe(alloc, file.path),
                .additions = file.additions,
                .deletions = file.deletions,
            } },
            .turn_finished => |turn| blk: {
                const outcome = try mem_utils.dupe(alloc, turn.outcome);
                errdefer mem_utils.free(alloc, outcome);
                const final_reply = try mem_utils.dupe(alloc, turn.final_reply);
                break :blk .{ .turn_finished = .{
                    .outcome = outcome,
                    .final_reply = final_reply,
                } };
            },
        };
        return copy;
    }

    /// Only call on an owned event, never on a borrowed producer/delivery view.
    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.payload) {
            .user_message => |message| mem_utils.free(alloc, message.text),
            .turn_started => {},
            .assistant_text => |text| mem_utils.free(alloc, text.text),
            .tool_started => |tool| {
                mem_utils.free(alloc, tool.call_id);
                mem_utils.free(alloc, tool.name);
                mem_utils.free(alloc, tool.target);
            },
            .tool_finished => |tool| {
                mem_utils.free(alloc, tool.call_id);
                mem_utils.free(alloc, tool.outcome);
                mem_utils.free(alloc, tool.summary);
            },
            .file_committed => |file| mem_utils.free(alloc, file.path),
            .turn_finished => |turn| {
                mem_utils.free(alloc, turn.outcome);
                mem_utils.free(alloc, turn.final_reply);
            },
        }
        self.* = undefined;
    }
};

pub const Subscriber = struct {
    kinds: std.EnumSet(EventKind),
    /// Conversation guidance follows only the explicitly selected root.
    /// Workspace observers leave this false and receive every root's events.
    foreground_only: bool = false,
    ctx: *anyopaque,
    /// Runs under the bus mutex. Copy retained data immediately and return;
    /// do not wait for worker processing or re-enter any method on this bus.
    /// The event pointer and its payload are borrowed only for this callback.
    deliver: *const fn (ctx: *anyopaque, event: *const Event) void,
};

pub const SubscriptionId = u64;

pub const Bus = struct {
    const Entry = struct { id: SubscriptionId, subscriber: Subscriber };

    mutex: std.Io.Mutex = .init,
    subscriber_count: std.atomic.Value(usize) = .init(0),
    subscribers: std.ArrayList(Entry) = .empty,
    sequence: u64 = 0,
    next_subscription_id: SubscriptionId = 1,
    foreground_turn_id: atomic_value.Value(u64) = .init(0),

    /// Serialize subscription routing with publication, without synthesizing a
    /// turn_finished event for a root that is still running in the background.
    pub fn setForegroundTurn(self: *Bus, turn_id: ?u64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.foreground_turn_id.store(turn_id orelse 0, .release);
    }

    /// Use the same allocator for every subscription and deinit. The caller
    /// keeps ctx alive until unsubscribe (or deinit) returns.
    pub fn subscribe(self: *Bus, alloc: Allocator, sub: Subscriber) Allocator.Error!SubscriptionId {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const id = self.next_subscription_id;
        try self.subscribers.append(alloc, .{ .id = id, .subscriber = sub });
        self.next_subscription_id += 1;
        self.subscriber_count.store(self.subscribers.items.len, .release);
        return id;
    }

    /// Synchronizes with in-progress callbacks. No delivery for this id can
    /// run after return. Unknown/removed ids are harmless and never reused.
    pub fn unsubscribe(self: *Bus, id: SubscriptionId) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.subscribers.items, 0..) |entry, index| {
            if (entry.id != id) continue;
            _ = self.subscribers.swapRemove(index);
            self.subscriber_count.store(self.subscribers.items.len, .release);
            return;
        }
    }

    /// Does not take ownership or allocate. With no subscribers, publishing
    /// performs only one atomic load and does not advance the sequence.
    pub fn publish(self: *Bus, event_without_seq: Event) void {
        if (self.subscriber_count.load(.acquire) == 0) return;

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // The last subscriber may have detached while we waited for the lock.
        if (self.subscribers.items.len == 0) return;

        self.sequence += 1;
        var event = event_without_seq;
        event.seq = self.sequence;
        const kind = std.meta.activeTag(event.payload);
        for (self.subscribers.items) |entry| {
            if (entry.subscriber.foreground_only and
                (event.turn_id == 0 or event.turn_id != self.foreground_turn_id.load(.acquire))) continue;
            if (entry.subscriber.kinds.contains(kind)) {
                entry.subscriber.deliver(entry.subscriber.ctx, &event);
            }
        }
    }

    /// Stop producers and subscription changes before teardown. Subscriber
    /// contexts and cloned events remain owned by their respective callers.
    pub fn deinit(self: *Bus, alloc: Allocator) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        mem_utils.deinitList(alloc, &self.subscribers);
        self.subscribers = .empty;
        self.subscriber_count.store(0, .release);
    }
};

/// Extracts a concise, bounded display target from a tool call's JSON arguments.
/// Shared by host side services and one-shot CLI observation publishers so all
/// async tracks observe identical tool targets.
pub fn extractToolTarget(arena: Allocator, tool_name: []const u8, arguments: ?[]const u8, subagent: bool) []const u8 {
    _ = tool_name;
    const json = arguments orelse return "";
    const parsed = std.json.parseFromSlice(std.json.Value, arena, json, .{}) catch return "";
    if (parsed.value != .object) return "";
    const outer = parsed.value.object;
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => outer,
    } else outer;
    const keys: []const []const u8 = if (subagent)
        &.{ "task", "message" }
    else
        &.{ "path", "file_path", "pattern", "query", "command", "url", "name", "session_id", "paths", "cwd", "uri", "source", "destination" };
    for (keys) |key| {
        const value = args.get(key) orelse continue;
        const text = switch (value) {
            .string => |text| text,
            .array => |items| if (items.items.len != 0 and items.items[0] == .string) items.items[0].string else continue,
            else => continue,
        };
        if (text.len == 0) continue;
        if (subagent) if (args.get("agent")) |agent| {
            if (agent == .string) return std.fmt.allocPrint(arena, "{s}: {s}", .{ agent.string, text }) catch text;
        };
        return text;
    }
    return "";
}

const test_events = [_]Event{
    .{ .seq = 99, .turn_id = 12, .at_ms = -1, .telemetry_ctx = .{ .trace_id = @splat(1), .span_id = @splat(2), .turn_id = 12, .step_id = 7 }, .payload = .{ .user_message = .{ .text = "update the module", .image_count = 2 } } },
    .{ .turn_id = 12, .at_ms = 1, .payload = .turn_started },
    .{ .turn_id = 12, .at_ms = 2, .payload = .{ .assistant_text = .{ .text = "reading the module" } } },
    .{ .turn_id = 12, .at_ms = 3, .payload = .{ .tool_started = .{ .call_id = "call-1", .name = "read_file", .target = "src/module.zig", .step_id = 7 } } },
    .{ .turn_id = 12, .at_ms = 4, .payload = .{ .tool_finished = .{ .call_id = "call-1", .outcome = "success", .summary = "read 20 lines" } } },
    .{ .turn_id = 12, .at_ms = 5, .payload = .{ .file_committed = .{ .path = "src/module.zig", .additions = 4, .deletions = 2 } } },
    .{ .turn_id = 12, .at_ms = 6, .payload = .{ .turn_finished = .{ .outcome = "completed", .final_reply = "updated the module" } } },
};

const TestCapture = struct {
    sequences: [test_events.len]u64 = undefined,
    count: usize = 0,

    fn deliver(ctx: *anyopaque, event: *const Event) void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.sequences[self.count] = event.seq;
        self.count += 1;
    }

    fn subscriber(self: *TestCapture, kinds: std.EnumSet(EventKind)) Subscriber {
        return .{ .kinds = kinds, .ctx = self, .deliver = deliver };
    }
};

test "root_observation unsubscribe preserves other subscriptions and never reuses ids" {
    const alloc = std.testing.allocator;
    var bus: Bus = .{};
    defer bus.deinit(alloc);
    var first: TestCapture = .{};
    var second: TestCapture = .{};
    var third: TestCapture = .{};
    const first_id = try bus.subscribe(alloc, first.subscriber(.initFull()));
    const second_id = try bus.subscribe(alloc, second.subscriber(.initFull()));
    bus.publish(test_events[1]);
    bus.unsubscribe(first_id);
    bus.publish(test_events[1]);
    const third_id = try bus.subscribe(alloc, third.subscriber(.initFull()));
    try std.testing.expect(first_id != second_id and second_id != third_id and first_id != third_id);
    bus.unsubscribe(first_id);
    bus.unsubscribe(0);
    bus.publish(test_events[1]);
    bus.unsubscribe(second_id);
    bus.unsubscribe(third_id);
    bus.publish(test_events[1]);

    try std.testing.expectEqualSlices(u64, &.{1}, first.sequences[0..first.count]);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, second.sequences[0..second.count]);
    try std.testing.expectEqualSlices(u64, &.{3}, third.sequences[0..third.count]);
    try std.testing.expectEqual(@as(u64, 3), bus.sequence);
}

test "root_observation delivery copies outlive every producer payload" {
    const Capture = struct {
        alloc: Allocator,
        events: [test_events.len]Event = undefined,
        count: usize = 0,
        failure: ?Allocator.Error = null,

        fn deliver(ctx: *anyopaque, event: *const Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events[self.count] = event.clone(self.alloc) catch |err| {
                self.failure = err;
                return;
            };
            self.count += 1;
        }

        fn deinit(self: *@This()) void {
            for (self.events[0..self.count]) |*event| event.deinit(self.alloc);
        }
    };
    const alloc = std.testing.allocator;
    var capture: Capture = .{ .alloc = alloc };
    defer capture.deinit();
    var bus: Bus = .{};
    defer bus.deinit(alloc);
    const id = try bus.subscribe(alloc, .{ .kinds = .initFull(), .ctx = &capture, .deliver = Capture.deliver });

    for (test_events) |event| {
        var producer = std.heap.ArenaAllocator.init(alloc);
        defer producer.deinit();
        var source = try event.clone(producer.allocator());
        defer source.deinit(producer.allocator());
        bus.publish(source);
        if (capture.failure) |err| return err;
    }
    bus.unsubscribe(id);

    try std.testing.expectEqual(test_events.len, capture.count);
    for (test_events, 0..) |event, index| {
        var expected = event;
        expected.seq = @intCast(index + 1);
        try std.testing.expectEqualDeep(expected, capture.events[index]);
    }
}

test "root_observation clones free every partial allocation" {
    const Check = struct {
        fn run(alloc: Allocator, event: Event) !void {
            var copy = try event.clone(alloc);
            defer copy.deinit(alloc);
            try std.testing.expectEqualDeep(event, copy);
        }
    };
    for (test_events) |event| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{event});
    }
}

test "root_observation concurrent publishers deliver the same strict total order" {
    const publisher_count = 4;
    const events_per_publisher = 128;
    const Record = struct { seq: u64, turn_id: u64, at_ms: i64 };
    const Capture = struct {
        records: [publisher_count * events_per_publisher]Record = undefined,
        count: usize = 0,

        fn deliver(ctx: *anyopaque, event: *const Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.records[self.count] = .{ .seq = event.seq, .turn_id = event.turn_id, .at_ms = event.at_ms };
            self.count += 1;
        }
    };
    const Publisher = struct {
        bus: *Bus,
        start: *std.Io.Event,
        ready: std.Io.Event = .unset,
        turn_id: u64,

        fn run(self: *@This()) void {
            const io = io_mod.getIo();
            self.ready.set(io);
            self.start.waitUncancelable(io);
            for (0..events_per_publisher) |index| {
                self.bus.publish(.{
                    .seq = 999,
                    .turn_id = self.turn_id,
                    .at_ms = @intCast(index),
                    .payload = .turn_started,
                });
            }
        }
    };
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var bus: Bus = .{};
    defer bus.deinit(alloc);
    var first: Capture = .{};
    var second: Capture = .{};
    _ = try bus.subscribe(alloc, .{ .kinds = .initFull(), .ctx = &first, .deliver = Capture.deliver });
    _ = try bus.subscribe(alloc, .{ .kinds = .initFull(), .ctx = &second, .deliver = Capture.deliver });
    var start: std.Io.Event = .unset;
    var publishers: [publisher_count]Publisher = undefined;
    var threads: [publisher_count]std.Thread = undefined;
    {
        var started: usize = 0;
        defer {
            start.set(io);
            for (threads[0..started]) |thread| thread.join();
        }
        for (&publishers, 0..) |*publisher, index| {
            publisher.* = .{ .bus = &bus, .start = &start, .turn_id = @intCast(index + 1) };
            threads[index] = try std.Thread.spawn(.{}, Publisher.run, .{publisher});
            started += 1;
        }
        for (&publishers) |*publisher| {
            try publisher.ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        }
    }

    try std.testing.expectEqual(publisher_count * events_per_publisher, first.count);
    try std.testing.expectEqual(first.count, second.count);
    var per_publisher = [_]usize{0} ** publisher_count;
    for (first.records, second.records, 0..) |a, b, index| {
        try std.testing.expectEqualDeep(a, b);
        try std.testing.expectEqual(@as(u64, @intCast(index + 1)), a.seq);
        try std.testing.expect(a.turn_id >= 1 and a.turn_id <= publisher_count);
        const publisher_index: usize = @intCast(a.turn_id - 1);
        try std.testing.expectEqual(@as(i64, @intCast(per_publisher[publisher_index])), a.at_ms);
        per_publisher[publisher_index] += 1;
    }
    for (per_publisher) |count| try std.testing.expectEqual(events_per_publisher, count);
}

test "root_observation unsubscribe waits for an in-progress delivery" {
    const Capture = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        finished: std.atomic.Value(bool) = .init(false),
        count: usize = 0,

        fn deliver(ctx: *anyopaque, _: *const Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            self.entered.set(io_mod.getIo());
            // Hold the callback only to expose unsubscribe's synchronization.
            self.release.waitUncancelable(io_mod.getIo());
            self.finished.store(true, .release);
        }
    };
    const Removal = struct {
        bus: *Bus,
        id: SubscriptionId,
        capture: *Capture,
        started: std.Io.Event = .unset,
        finished: std.Io.Event = .unset,
        returned_after_delivery: bool = false,

        fn run(self: *@This()) void {
            self.started.set(io_mod.getIo());
            self.bus.unsubscribe(self.id);
            self.returned_after_delivery = self.capture.finished.load(.acquire);
            self.finished.set(io_mod.getIo());
        }
    };
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var bus: Bus = .{};
    defer bus.deinit(alloc);
    var capture: Capture = .{};
    const id = try bus.subscribe(alloc, .{ .kinds = .initFull(), .ctx = &capture, .deliver = Capture.deliver });
    var removal: Removal = .{ .bus = &bus, .id = id, .capture = &capture };
    {
        const publisher = try std.Thread.spawn(.{}, Bus.publish, .{ &bus, test_events[1] });
        var remover: ?std.Thread = null;
        defer {
            capture.release.set(io);
            publisher.join();
            if (remover) |thread| thread.join();
        }
        try capture.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        remover = try std.Thread.spawn(.{}, Removal.run, .{&removal});
        try removal.started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        try std.testing.expectError(error.Timeout, removal.finished.waitTimeout(io, .{
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) },
        }));
    }
    try std.testing.expect(removal.returned_after_delivery);
    bus.publish(test_events[1]);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}

test "root_observation empty publish skips a held mutex and preserves storage and sequence" {
    const Publisher = struct {
        bus: *Bus,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.bus.publish(test_events[0]);
            self.finished.set(io_mod.getIo());
        }
    };
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var bus: Bus = .{};
    defer bus.deinit(alloc);
    var capture: TestCapture = .{};
    for (0..2) |iteration| {
        if (iteration == 1) {
            const id = try bus.subscribe(alloc, capture.subscriber(.initFull()));
            bus.publish(test_events[1]);
            bus.unsubscribe(id);
        }
        const sequence = bus.sequence;
        const capacity = bus.subscribers.capacity;
        const storage = bus.subscribers.items.ptr;
        var publisher: Publisher = .{ .bus = &bus };
        var thread: ?std.Thread = null;
        bus.mutex.lockUncancelable(io);
        {
            defer {
                bus.mutex.unlock(io);
                if (thread) |running| running.join();
            }
            thread = try std.Thread.spawn(.{}, Publisher.run, .{&publisher});
            try publisher.finished.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
            try std.testing.expectEqual(sequence, bus.sequence);
            try std.testing.expectEqual(capacity, bus.subscribers.capacity);
            try std.testing.expectEqual(storage, bus.subscribers.items.ptr);
            try std.testing.expectEqual(@as(usize, 0), bus.subscribers.items.len);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}

test "root_observation extractToolTarget summarizes standard tools and subagents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "src/app.py",
        extractToolTarget(a, "edit_file", "{\"path\":\"src/app.py\"}", false),
    );
    try std.testing.expectEqualStrings(
        "scout: inspect parser",
        extractToolTarget(a, "spawn_agent", "{\"agent\":\"scout\",\"task\":\"inspect parser\"}", true),
    );
}
