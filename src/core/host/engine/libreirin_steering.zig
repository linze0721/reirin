const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const io_mod = @import("../../shared/io.zig");
const types = @import("../../shared/types.zig");
const drafts = @import("../drafts.zig");

const Allocator = std.mem.Allocator;

pub const max_message_bytes: usize = 64 * 1024;
const max_messages: usize = 64;
const max_queued_bytes: usize = 1024 * 1024;

const EnqueueError = Allocator.Error || error{
    EmptySteeringMessage,
    SteeringMessageTooLarge,
    SteeringQueueFull,
    SteeringNotActive,
};

pub const Entry = struct {
    turn: types.UserTurn,
    admission_sequence: u64 = 0,
    original: ?drafts.Snapshot = null,

    fn dupe(self: Entry, alloc: Allocator) !Entry {
        const turn = try types.dupeUserTurn(alloc, self.turn);
        errdefer types.freeUserTurn(alloc, turn);
        var original = if (self.original) |value| try value.dupeOriginal(alloc) else null;
        errdefer if (original) |*value| value.deinit();
        if (original) |*copy| {
            if (self.original.?.skill_selection) |selection| copy.skill_selection = try selection.dupe(copy.arena.allocator());
        }
        return .{ .turn = turn, .admission_sequence = self.admission_sequence, .original = original };
    }

    pub fn deinit(self: *Entry, alloc: Allocator) void {
        types.freeUserTurn(alloc, self.turn);
        if (self.original) |*value| value.deinit();
        self.* = undefined;
    }
};

pub const Admission = struct {
    admission_sequence: u64 = 0,
    original: ?*drafts.Snapshot = null,
};

/// Owns bounded steering turns shared by the ACP reader and prompt worker.
pub const Runtime = struct {
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayListUnmanaged(Entry) = .empty,
    queued_bytes: usize = 0,
    accepting: bool = false,
    /// Set before publishing the runtime; the session owner outlives this queue.
    telemetry_ctx: telemetry.Context = .{},
    discarded_context: ?*anyopaque = null,
    discarded_fn: ?*const fn (*anyopaque, []const u8) void = null,

    pub fn open(self: *Runtime, alloc: Allocator) void {
        self.close(alloc, "new_turn");
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = true;
    }

    pub fn enqueue(self: *Runtime, alloc: Allocator, turn: types.UserTurn) EnqueueError!void {
        var prepared = try self.prepare(alloc, turn);
        defer prepared.deinit();
        prepared.commit(.{});
    }

    /// Reserves admission while retaining the queue lock until commit or abort.
    pub fn prepare(self: *Runtime, alloc: Allocator, turn: types.UserTurn) EnqueueError!Prepared {
        if (turn.text.len == 0) return error.EmptySteeringMessage;
        if (turn.text.len > max_message_bytes) return error.SteeringMessageTooLarge;
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting) return error.SteeringNotActive;
        if (self.messages.items.len >= max_messages or self.queued_bytes > max_queued_bytes - turn.text.len) return error.SteeringQueueFull;
        const owned = try types.dupeUserTurn(alloc, turn);
        errdefer types.freeUserTurn(alloc, owned);
        try self.messages.ensureUnusedCapacity(alloc, 1);
        return .{ .runtime = self, .alloc = alloc, .turn = owned };
    }

    pub fn isAccepting(self: *Runtime) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.accepting;
    }

    /// Owns a snapshot without consuming or closing admitted steering.
    pub fn snapshotForRestore(self: *Runtime, alloc: Allocator) ![]Entry {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.messages.items.len == 0) return &.{};
        const turns = try alloc.alloc(Entry, self.messages.items.len);
        errdefer alloc.free(turns);
        var copied: usize = 0;
        errdefer for (turns[0..copied]) |*entry| entry.deinit(alloc);
        for (self.messages.items, turns) |entry, *copy| {
            copy.* = try entry.dupe(alloc);
            copied += 1;
        }
        return turns;
    }

    /// A successful durable restore removes only the admitted identities it owns.
    /// Queue mutation only; the restoring owner notifies presentation after unlock.
    pub fn discardRestored(self: *Runtime, backing: Allocator, ids: []const []const u8) void {
        for (ids) |id| {
            self.mutex.lockUncancelable(io_mod.getIo());
            var removed: ?Entry = for (self.messages.items, 0..) |entry, index| {
                const actual = entry.turn.presentation_id orelse continue;
                if (!std.mem.eql(u8, actual, id)) continue;
                self.queued_bytes -= entry.turn.text.len;
                break self.messages.orderedRemove(index);
            } else null;
            self.mutex.unlock(io_mod.getIo());
            if (removed) |*entry| {
                entry.deinit(backing);
            }
        }
    }

    /// Returns owned user turns; consumed originals no longer belong to a queue.
    pub fn takeAll(
        self: *Runtime,
        backing: Allocator,
        result_alloc: Allocator,
        close_if_empty: bool,
    ) Allocator.Error![]types.UserTurn {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.messages.items.len == 0) {
            if (close_if_empty) self.accepting = false;
            return &.{};
        }
        const result = try result_alloc.alloc(types.UserTurn, self.messages.items.len);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |turn| types.freeUserTurn(result_alloc, turn);
            mem_utils.free(result_alloc, result);
        }
        if (backing.ptr == result_alloc.ptr and backing.vtable == result_alloc.vtable) {
            for (self.messages.items, result) |*entry, *turn| {
                turn.* = entry.turn;
                if (entry.original) |*original| original.deinit();
            }
        } else {
            for (self.messages.items, result) |entry, *turn| {
                turn.* = try types.dupeUserTurn(result_alloc, entry.turn);
                copied += 1;
            }
            for (self.messages.items) |*entry| entry.deinit(backing);
        }
        self.messages.clearRetainingCapacity();
        self.queued_bytes = 0;
        return result;
    }

    pub fn headSequence(self: *Runtime) ?u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return if (self.messages.items.len == 0) null else self.messages.items[0].admission_sequence;
    }

    /// Borrows the queue head. The hosted caller retains its root admission fence.
    pub fn peekHead(self: *Runtime) ?Entry {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return if (self.messages.items.len == 0) null else self.messages.items[0];
    }

    /// Transfers the exact queue head after all fallible prompt preparation.
    pub fn takeHead(self: *Runtime) ?Entry {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.messages.items.len == 0) return null;
        const entry = self.messages.orderedRemove(0);
        self.queued_bytes -= entry.turn.text.len;
        return entry;
    }

    pub fn close(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.accepting = false;
        var discarded = self.messages;
        self.messages = .empty;
        const queued_bytes = self.queued_bytes;
        self.queued_bytes = 0;
        self.mutex.unlock(io_mod.getIo());

        if (discarded.items.len > 0) {
            telemetry.log(.info, "libreirin", self.telemetry_ctx, "dropped steering messages={d} bytes={d} reason={s}", .{ discarded.items.len, queued_bytes, reason });
        }
        for (discarded.items) |*entry| {
            if (entry.turn.presentation_id) |id| if (self.discarded_fn) |callback| callback(self.discarded_context.?, id);
            entry.deinit(alloc);
        }
        discarded.deinit(alloc);
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.close(alloc, "runtime_deinit");
        self.messages.deinit(alloc);
        self.* = .{};
    }
};

pub const Prepared = struct {
    runtime: ?*Runtime,
    alloc: Allocator,
    turn: types.UserTurn,

    pub fn commit(self: *Prepared, admission: Admission) void {
        const runtime = self.runtime.?;
        runtime.messages.appendAssumeCapacity(.{
            .turn = self.turn,
            .admission_sequence = admission.admission_sequence,
            .original = if (admission.original) |original| original.* else null,
        });
        if (admission.original) |original| original.* = undefined;
        runtime.queued_bytes += self.turn.text.len;
        self.runtime = null;
        runtime.mutex.unlock(io_mod.getIo());
    }

    pub fn deinit(self: *Prepared) void {
        const runtime = self.runtime orelse return;
        types.freeUserTurn(self.alloc, self.turn);
        self.runtime = null;
        runtime.mutex.unlock(io_mod.getIo());
    }
};

test "plain FIFO heads retain original draft and immutable empty skill capture" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var store = drafts.Store.initMemory(alloc);
            defer store.deinit();
            const revision = try store.update(0, "same", &.{}, &.{}, null, null);
            var original = try store.snapshot(alloc);
            var owns_original = true;
            defer if (owns_original) original.deinit();
            original.skill_selection = .{};
            var runtime: Runtime = .{};
            defer runtime.deinit(alloc);
            runtime.open(alloc);
            var first = try runtime.prepare(alloc, .{ .text = @constCast("same"), .presentation_id = "draft-origin-A-7" });
            defer first.deinit();
            first.commit(.{ .admission_sequence = 1, .original = &original });
            owns_original = false;
            var later = try runtime.prepare(alloc, .{ .text = @constCast("same"), .presentation_id = "draft-origin-B-7" });
            defer later.deinit();
            later.commit(.{ .admission_sequence = 3 });
            try std.testing.expectEqual(@as(?u64, 1), runtime.headSequence());
            const borrowed = runtime.peekHead().?;
            try std.testing.expectEqual(revision, borrowed.original.?.draft.revision);
            try std.testing.expect(borrowed.original.?.skill_selection != null);
            const snapshot = try runtime.snapshotForRestore(alloc);
            defer {
                for (snapshot) |*entry| entry.deinit(alloc);
                alloc.free(snapshot);
            }
            try std.testing.expectEqual(@as(u64, 1), snapshot[0].admission_sequence);
            try std.testing.expectEqual(@as(u64, 3), snapshot[1].admission_sequence);
            try std.testing.expect(snapshot[0].original.?.draft.text.ptr != borrowed.original.?.draft.text.ptr);
            var taken = runtime.takeHead().?;
            defer taken.deinit(alloc);
            try std.testing.expectEqual(@as(u64, 1), taken.admission_sequence);
            try std.testing.expectEqualStrings("draft-origin-A-7", taken.turn.presentation_id.?);
            try std.testing.expectEqual(revision, taken.original.?.draft.revision);
            try std.testing.expectEqual(@as(?u64, 3), runtime.headSequence());
            try std.testing.expectEqualStrings("same", snapshot[0].original.?.draft.text);
            var next = runtime.takeHead().?;
            defer next.deinit(alloc);
            try std.testing.expectEqualStrings("draft-origin-B-7", next.turn.presentation_id.?);
            try std.testing.expect(runtime.headSequence() == null);
        }
    }.run, .{});
}

test "steering restore snapshot retains both identical admissions until durable removal" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            const backing = std.testing.allocator;
            var runtime: Runtime = .{};
            defer runtime.deinit(backing);
            runtime.open(backing);
            try runtime.enqueue(backing, .{ .text = @constCast("same"), .presentation_id = "draft-origin-A-7" });
            try runtime.enqueue(backing, .{ .text = @constCast("same"), .presentation_id = "draft-origin-B-7" });
            const snapshot = runtime.snapshotForRestore(alloc) catch |err| {
                try std.testing.expectEqual(@as(usize, 2), runtime.messages.items.len);
                try std.testing.expectEqualStrings("draft-origin-A-7", runtime.messages.items[0].turn.presentation_id.?);
                try std.testing.expectEqualStrings("draft-origin-B-7", runtime.messages.items[1].turn.presentation_id.?);
                return err;
            };
            defer {
                for (snapshot) |*entry| entry.deinit(alloc);
                alloc.free(snapshot);
            }
            try std.testing.expectEqual(@as(usize, 2), runtime.messages.items.len);
            try std.testing.expect(snapshot[0].turn.presentation_id.?.ptr != runtime.messages.items[0].turn.presentation_id.?.ptr);
            runtime.discardRestored(backing, &.{"draft-origin-A-7"});
            const remaining = try runtime.takeAll(backing, backing, false);
            defer {
                for (remaining) |turn| types.freeUserTurn(backing, turn);
                backing.free(remaining);
            }
            try std.testing.expectEqual(@as(usize, 1), remaining.len);
            try std.testing.expectEqualStrings("draft-origin-B-7", remaining[0].presentation_id.?);
            try std.testing.expectEqualStrings("draft-origin-A-7", snapshot[0].turn.presentation_id.?);
            try std.testing.expectEqualStrings("draft-origin-B-7", snapshot[1].turn.presentation_id.?);
        }
    }.run, .{});
}

test "steering admission copies identity and only discards unconsumed cards" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        runtime: *Runtime,
        count: usize = 0,
        id: [64]u8 = undefined,
        len: usize = 0,
        fn discarded(raw: *anyopaque, id: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // The callback may re-enter the queue: notification holds no lock.
            _ = self.runtime.isAccepting();
            @memcpy(self.id[0..id.len], id);
            self.len = id.len;
            self.count += 1;
        }
    };
    var runtime: Runtime = .{};
    var capture: Capture = .{ .runtime = &runtime };
    runtime.discarded_context = &capture;
    runtime.discarded_fn = Capture.discarded;
    defer runtime.deinit(alloc);
    runtime.open(alloc);
    var id = "draft-origin-1".*;
    try runtime.enqueue(alloc, .{ .text = @constCast("identical text"), .presentation_id = &id });
    @memset(&id, 'x');
    const consumed = try runtime.takeAll(alloc, alloc, false);
    defer {
        for (consumed) |turn| types.freeUserTurn(alloc, turn);
        alloc.free(consumed);
    }
    try std.testing.expectEqualStrings("draft-origin-1", consumed[0].presentation_id.?);
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    try runtime.enqueue(alloc, .{ .text = @constCast("identical text"), .presentation_id = "draft-origin-2" });
    runtime.close(alloc, "cancelled");
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqualStrings("draft-origin-2", capture.id[0..capture.len]);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueue(alloc, .{ .text = @constCast("identical text"), .presentation_id = "draft-origin-3" }));
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}

test "prepared steering aborts without admission and commits without allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var runtime: Runtime = .{};
            defer runtime.deinit(alloc);
            runtime.open(alloc);
            var aborted = try runtime.prepare(alloc, .{ .text = @constCast("same"), .presentation_id = "draft-origin-1" });
            aborted.deinit();
            try std.testing.expectEqual(@as(usize, 0), runtime.messages.items.len);
            var admitted = try runtime.prepare(alloc, .{ .text = @constCast("same"), .presentation_id = "draft-origin-2" });
            defer admitted.deinit();
            admitted.commit(.{});
            try std.testing.expectEqual(@as(usize, 1), runtime.messages.items.len);
            try std.testing.expectEqualStrings("draft-origin-2", runtime.messages.items[0].turn.presentation_id.?);
        }
    }.run, .{});
}

test "libreirin steering runtime bounds each message and total queue" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.open(alloc);

    try std.testing.expectError(error.EmptySteeringMessage, runtime.enqueue(alloc, .{ .text = @constCast("") }));
    const oversized = try alloc.alloc(u8, max_message_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.SteeringMessageTooLarge, runtime.enqueue(alloc, .{ .text = @constCast(oversized) }));

    for (0..max_messages) |_| try runtime.enqueue(alloc, .{ .text = @constCast("x") });
    try std.testing.expectError(error.SteeringQueueFull, runtime.enqueue(alloc, .{ .text = @constCast("overflow") }));

    runtime.open(alloc);
    const message = "x" ** max_message_bytes;
    for (0..max_queued_bytes / max_message_bytes) |_| try runtime.enqueue(alloc, .{ .text = @constCast(message) });
    try std.testing.expectError(error.SteeringQueueFull, runtime.enqueue(alloc, .{ .text = @constCast("x") }));
}

test "libreirin steering preserves order, rejects late messages and discards replaced turn input" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueue(alloc, .{ .text = @constCast("before turn") }));

    runtime.open(alloc);
    try runtime.enqueue(alloc, .{ .text = @constCast("obsolete turn") });
    runtime.open(alloc);
    try runtime.enqueue(alloc, .{ .text = @constCast("first") });
    try runtime.enqueue(alloc, .{ .text = @constCast("second") });
    const messages = try runtime.takeAll(alloc, alloc, true);
    defer {
        for (messages) |text| types.freeUserTurn(alloc, text);
        alloc.free(messages);
    }
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqualStrings("first", messages[0].text);
    try std.testing.expectEqualStrings("second", messages[1].text);
    const final = try runtime.takeAll(alloc, alloc, true);
    defer alloc.free(final);
    try std.testing.expectEqual(@as(usize, 0), final.len);
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueue(alloc, .{ .text = @constCast("late input") }));

    runtime.open(alloc);
    try runtime.enqueue(alloc, .{ .text = @constCast("cancelled turn") });
    runtime.close(alloc, "cancelled");
    try std.testing.expectError(error.SteeringNotActive, runtime.enqueue(alloc, .{ .text = @constCast("after cancel") }));
    runtime.open(alloc);
    const reopened = try runtime.takeAll(alloc, alloc, false);
    defer alloc.free(reopened);
    try std.testing.expectEqual(@as(usize, 0), reopened.len);
}

test "libreirin steering discard logs retain runtime session attribution" {
    const test_env = @import("../../shared/test_env.zig");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const previous_settings = telemetry.settings();
    telemetry.configure(.{ .enabled = false });
    defer telemetry.configure(previous_settings);
    var previous_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous_path = telemetry.logPathOverride(&previous_buffer);
    telemetry.setLogPath("");
    defer telemetry.setLogPath(previous_path);
    try home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/sessions/steering-a");
    try home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/sessions/steering-b");
    var first: Runtime = .{ .telemetry_ctx = .{ .session_id = "steering-a" } };
    defer first.deinit(alloc);
    var second: Runtime = .{ .telemetry_ctx = .{ .session_id = "steering-b" } };
    defer second.deinit(alloc);
    first.open(alloc);
    try first.enqueue(alloc, .{ .text = @constCast("first pending message") });
    second.open(alloc);
    try second.enqueue(alloc, .{ .text = @constCast("second pending message") });
    first.close(alloc, "cancelled");
    second.close(alloc, "cancelled");
    telemetry.flush();
    for ([_]telemetry.Context{ first.telemetry_ctx, second.telemetry_ctx }) |ctx| {
        var path_buffer: [telemetry.max_path_bytes]u8 = undefined;
        const path = telemetry.currentPath(ctx, &path_buffer).?;
        const bytes = try test_env.readAbsoluteFile(alloc, path, 4096);
        defer alloc.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(ctx.session_id.?, parsed.value.object.get("attrs").?.object.get("session.id").?.string);
    }
}
