//! Bounded set of active one-shot effects. A queued effect has no start time
//! until the first frame that paints it commits; a restored attempt never
//! stamps, so the retry shows the effect from progress 0 and the whole
//! transition is visible once.

const std = @import("std");
const spec = @import("spec.zig");
const clock = @import("clock.zig");

const EffectId = spec.EffectId;

/// Surface an effect animates. One active effect per key.
pub const Surface = enum {
    /// A transcript row identified by its entry id.
    transcript_row,
    /// The activity row; `id` is the activity revision.
    activity,
    /// A progress panel node identified by its node index.
    progress_node,
    /// A picker, menu, question, or approval selection.
    selection,
    /// A settled tool row's duration text, by entry id.
    transcript_duration,
    /// The newest streamed run, by stream delta sequence.
    stream_tail,
    /// The one-time welcome wordmark reveal.
    welcome,
    /// Inline catalog panel reveal and meter fill transitions.
    panel,
};

pub const Key = struct {
    surface: Surface,
    id: u32,

    pub fn eql(a: Key, b: Key) bool {
        return a.surface == b.surface and a.id == b.id;
    }
};

pub const Active = struct {
    effect: EffectId,
    key: Key,
    /// Awake-clock ms of the first committed frame that painted it.
    start_ms: ?i64 = null,
    /// Queue order; lower is older.
    seq: u32,
    /// A selection move carries its departed logical row, never a screen y.
    prev_index: ?usize = null,

    /// Start time painters use for this attempt: the stamped start, or the
    /// sample time for a frame that would be its first.
    pub fn startFor(self: Active, sample: clock.Sample) i64 {
        return self.start_ms orelse sample.now_ms;
    }
};

pub const capacity = 8;

/// Keys painted by one frame attempt; published with the committed frame.
pub const Painted = struct {
    keys: [capacity]Key = undefined,
    len: u8 = 0,

    pub fn add(self: *Painted, key: Key) void {
        for (self.keys[0..self.len]) |existing| if (existing.eql(key)) return;
        if (self.len == capacity) return;
        self.keys[self.len] = key;
        self.len += 1;
    }

    pub fn contains(self: *const Painted, key: Key) bool {
        for (self.keys[0..self.len]) |existing| if (existing.eql(key)) return true;
        return false;
    }
};

pub const ActiveSet = struct {
    items: [capacity]Active = undefined,
    len: u8 = 0,
    next_seq: u32 = 0,

    pub fn slice(self: *const ActiveSet) []const Active {
        return self.items[0..self.len];
    }

    pub fn find(self: *const ActiveSet, key: Key) ?Active {
        for (self.slice()) |item| if (item.key.eql(key)) return item;
        return null;
    }

    /// Queues `effect` on `key`. The same effect on the same key keeps its
    /// state; a different effect replaces it. At capacity the oldest effect
    /// on the same surface is retired first, then the oldest overall.
    pub fn queue(self: *ActiveSet, effect: EffectId, key: Key) void {
        if (self.indexOf(key)) |index| {
            if (self.items[index].effect == effect) return;
            self.removeAt(index);
        }
        if (self.len == capacity) self.removeAt(self.oldest(key.surface) orelse self.oldest(null).?);
        self.items[self.len] = .{ .effect = effect, .key = key, .seq = self.next_seq };
        self.next_seq +%= 1;
        self.len += 1;
    }

    /// Queues `effect` on `key` from the beginning, replacing any effect on
    /// that key even when it is the same one. The restarted entry has no
    /// start time until the next committed frame that paints it stamps one.
    pub fn restart(self: *ActiveSet, effect: EffectId, key: Key) void {
        if (self.indexOf(key)) |index| self.removeAt(index);
        self.queue(effect, key);
    }

    /// Like `restart`, but remembers the departing row of a selection move.
    pub fn restartSelection(self: *ActiveSet, key: Key, prev_index: usize) void {
        std.debug.assert(key.surface == .selection);
        self.restart(.selection, key);
        self.items[self.len - 1].prev_index = prev_index;
    }

    /// Drops a transition that lost its target before the next frame.
    pub fn remove(self: *ActiveSet, key: Key) void {
        if (self.indexOf(key)) |index| self.removeAt(index);
    }

    /// Publishes a committed frame: stamps the first start of every effect
    /// it painted, drops queued effects whose surface it did not show, and
    /// retires tweens that have settled.
    pub fn commit(self: *ActiveSet, painted: *const Painted, sample_ms: i64) void {
        var index: usize = 0;
        while (index < self.len) {
            const item = &self.items[index];
            if (painted.contains(item.key)) {
                if (item.start_ms == null) item.start_ms = sample_ms;
            } else if (item.start_ms == null) {
                self.removeAt(index);
                continue;
            }
            if (settled(item.*, sample_ms)) {
                self.removeAt(index);
                continue;
            }
            index += 1;
        }
    }

    fn settled(item: Active, now_ms: i64) bool {
        const start = item.start_ms.?;
        return switch (spec.specs.get(item.effect).kind) {
            .tween => |tween| clock.tweenDoneAt(tween, start, now_ms),
            .loop => false,
        };
    }

    fn indexOf(self: *const ActiveSet, key: Key) ?usize {
        for (self.slice(), 0..) |item, index| if (item.key.eql(key)) return index;
        return null;
    }

    fn oldest(self: *const ActiveSet, surface: ?Surface) ?usize {
        var found: ?usize = null;
        for (self.slice(), 0..) |item, index| {
            if (surface) |value| if (item.key.surface != value) continue;
            if (found == null or item.seq -% self.items[found.?].seq > std.math.maxInt(u32) / 2) found = index;
        }
        return found;
    }

    fn removeAt(self: *ActiveSet, index: usize) void {
        std.mem.copyForwards(Active, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
        self.len -= 1;
    }
};

fn rowKey(id: u32) Key {
    return .{ .surface = .transcript_row, .id = id };
}

test "restored attempts never stamp a start and the retry shows progress 0" {
    var set: ActiveSet = .{};
    set.queue(.marker_hold, rowKey(7));
    const queued = set.find(rowKey(7)).?;
    try std.testing.expectEqual(@as(?i64, null), queued.start_ms);

    // Attempt at 1_000 paints but is restored: nothing is published.
    const first: clock.Sample = .{ .now_ms = 1_000 };
    try std.testing.expectEqual(@as(u16, 0), first.tweenProgress(.marker_hold, queued.startFor(first)));

    // Retry at 1_200 still starts from 0 and the commit stamps 1_200.
    const retry: clock.Sample = .{ .now_ms = 1_200 };
    const again = set.find(rowKey(7)).?;
    try std.testing.expectEqual(@as(u16, 0), retry.tweenProgress(.marker_hold, again.startFor(retry)));
    var painted: Painted = .{};
    painted.add(rowKey(7));
    set.commit(&painted, retry.now_ms);
    try std.testing.expectEqual(@as(?i64, 1_200), set.find(rowKey(7)).?.start_ms);

    // Later commits keep the first start, then retire the settled tween.
    set.commit(&painted, 1_280);
    try std.testing.expectEqual(@as(?i64, 1_200), set.find(rowKey(7)).?.start_ms);
    set.commit(&.{}, 1_360);
    try std.testing.expect(set.find(rowKey(7)) == null);
}

test "committed frames drop queued effects they did not show" {
    var set: ActiveSet = .{};
    set.queue(.marker_hold, rowKey(1));
    set.queue(.marker_hold, rowKey(2));
    var painted: Painted = .{};
    painted.add(rowKey(2));
    set.commit(&painted, 50);
    try std.testing.expect(set.find(rowKey(1)) == null);
    try std.testing.expectEqual(@as(?i64, 50), set.find(rowKey(2)).?.start_ms);
    // A stamped effect keeps running while its surface is off-frame.
    set.commit(&.{}, 100);
    try std.testing.expect(set.find(rowKey(2)) != null);
}

test "queue dedupes by key and retires the oldest same-surface effect at capacity" {
    var set: ActiveSet = .{};
    set.queue(.marker_hold, rowKey(1));
    set.queue(.marker_hold, rowKey(1));
    try std.testing.expectEqual(@as(u8, 1), set.len);
    set.queue(.marker_settle, rowKey(1));
    try std.testing.expectEqual(@as(u8, 1), set.len);
    try std.testing.expectEqual(EffectId.marker_settle, set.find(rowKey(1)).?.effect);

    set.queue(.selection, .{ .surface = .selection, .id = 0 });
    for (2..capacity) |id| set.queue(.marker_hold, rowKey(@intCast(id)));
    try std.testing.expectEqual(@as(u8, capacity), set.len);
    set.queue(.marker_hold, rowKey(99));
    try std.testing.expectEqual(@as(u8, capacity), set.len);
    try std.testing.expect(set.find(rowKey(1)) == null);
    try std.testing.expect(set.find(.{ .surface = .selection, .id = 0 }) != null);
    try std.testing.expect(set.find(rowKey(99)) != null);

    // A surface with no other entries falls back to the oldest overall.
    set.queue(.label_crossfade, .{ .surface = .activity, .id = 0 });
    try std.testing.expect(set.find(.{ .surface = .selection, .id = 0 }) == null);
}
