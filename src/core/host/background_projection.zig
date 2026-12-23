//! Read-only presentation retained for a detached root. Product execution and
//! durable result/report lifetime remain owned by the background runtime.
const std = @import("std");
const transcript = @import("transcript.zig");
const coordinator = @import("../agent/root_turn_coordinator.zig");
const worker = @import("../agent/worker_runtime.zig");
const child_store = @import("../session/session_child_store.zig");
const Allocator = std.mem.Allocator;

pub const Projection = struct {
    model: transcript.TranscriptModel,
    capability: ?child_store.SessionChildCapability = null,

    fn destroy(self: *Projection, alloc: Allocator) void {
        self.model.deinit();
        if (self.capability) |*capability| capability.deinit();
        alloc.destroy(self);
    }
};

pub const State = struct {
    models: std.AutoHashMapUnmanaged(u64, *Projection) = .empty,
    /// One open background view per connection; a new subscription replaces it.
    subscribers: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        var models = self.models.valueIterator();
        while (models.next()) |model| model.*.destroy(alloc);
        self.models.deinit(alloc);
        self.subscribers.deinit(alloc);
        self.* = .{};
    }

    pub fn retain(self: *State, alloc: Allocator, root_id: u64, detail: *coordinator.BackgroundTurnDetail, workspace_root: []const u8, retainer: ?transcript.DetailRetainer) !*Projection {
        if (self.models.get(root_id)) |existing| return existing;
        const retained = try alloc.create(Projection);
        retained.* = .{ .model = transcript.TranscriptModel.init(alloc) };
        errdefer retained.destroy(alloc);
        // The projection outlives the caller's detail: its capability must be
        // owned by the allocator that destroy later frees it with.
        if (detail.capability) |*capability| std.debug.assert(capability.impl.alloc.ptr == alloc.ptr);
        retained.capability = detail.capability;
        detail.capability = null;
        try retained.model.setSession(if (retained.capability) |*capability| capability else null, workspace_root);
        if (retainer) |binding| retained.model.setDetailRetainer(binding);
        for (detail.history, 0..) |source, index| {
            var turn = source;
            switch (turn) {
                .assistant => |*value| value.user.root_turn_id = root_id,
                .interrupted => |*value| value.user.root_turn_id = root_id,
                .compacted_summary => {},
            }
            try retained.model.appendHistory(turn, index);
            retained.model.clearEvents();
        }
        for (detail.events) |entry| {
            retained.model.setTurnId(root_id);
            try retained.model.apply(entry.event);
            retained.model.clearEvents();
        }
        try self.models.put(alloc, root_id, retained);
        return retained;
    }

    pub fn apply(self: *State, root_id: u64, event: worker.WorkerEvent) !?*Projection {
        const retained = self.models.get(root_id) orelse return null;
        retained.model.setTurnId(root_id);
        try retained.model.apply(event);
        return retained;
    }

    pub fn subscribe(self: *State, alloc: Allocator, connection_id: u64, root_id: u64) !void {
        try self.subscribers.put(alloc, connection_id, root_id);
    }

    pub fn unsubscribe(self: *State, connection_id: u64, root_id: u64) void {
        if (self.subscribers.get(connection_id)) |open| if (open == root_id) {
            _ = self.subscribers.remove(connection_id);
        };
    }

    pub fn detach(self: *State, connection_id: u64) void {
        _ = self.subscribers.remove(connection_id);
    }

    pub fn subscribed(self: *const State, connection_id: u64, root_id: u64) bool {
        return self.subscribers.get(connection_id) == root_id;
    }

    pub fn remove(self: *State, alloc: Allocator, root_id: u64) void {
        if (self.models.fetchRemove(root_id)) |removed| removed.value.destroy(alloc);
        var subscribers = self.subscribers.iterator();
        while (subscribers.next()) |entry| if (entry.value_ptr.* == root_id) {
            _ = self.subscribers.remove(entry.key_ptr.*);
        };
    }

    /// Settled projections can be rebuilt from retained root history; eviction
    /// here is independent of whether their rows can still be opened.
    pub fn prune(self: *State, alloc: Allocator, rows: anytype) void {
        var models = self.models.keyIterator();
        while (models.next()) |root_id| {
            const keep = for (rows) |row| {
                if (row.turn_id == root_id.*) break !row.reported and !std.mem.eql(u8, row.state, "cancelled");
            } else false;
            if (!keep) self.remove(alloc, root_id.*);
        }
    }
};

test "background presentation retains detached prose and limits subscriptions to one root per connection" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var detail: coordinator.BackgroundTurnDetail = .{
        .turn = .{ .id = 7, .request = try alloc.dupe(u8, "background request"), .state = .background_running, .final_reply = &.{}, .changed_files = &.{} },
        .events = try alloc.alloc(coordinator.DetailEvent, 2),
    };
    detail.events[0] = .{ .at_ms = 1, .event = try worker.dupeWorkerEvent(alloc, .{ .begin_prompt = .{ .text = @constCast("background request"), .root_turn_id = 7 } }) };
    detail.events[1] = .{ .at_ms = 2, .event = try worker.dupeWorkerEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("retained background prose") } }) };
    defer detail.deinit(alloc);
    const retained = try state.retain(alloc, 7, &detail, "/workspace", null);
    try std.testing.expectEqualStrings("t7", retained.model.blocks.items[0].turn_id.?);
    try std.testing.expectEqualStrings("retained background prose", retained.model.blocks.items[1].text.?.literal);
    try state.subscribe(alloc, 11, 7);
    try std.testing.expect(state.subscribed(11, 7));
    try std.testing.expect(!state.subscribed(12, 7));
    try state.subscribe(alloc, 11, 8);
    try std.testing.expect(!state.subscribed(11, 7));
    try std.testing.expect(state.subscribed(11, 8));
    state.detach(11);
    try std.testing.expectEqual(@as(u32, 0), state.subscribers.count());
    try state.subscribe(alloc, 12, 7);
    state.remove(alloc, 7);
    try std.testing.expectEqual(@as(u32, 0), state.models.count());
    try std.testing.expectEqual(@as(u32, 0), state.subscribers.count());
}
