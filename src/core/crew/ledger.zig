//! Pure in-memory `/crew` project progress: XP, counters, the clean-call
//! streak, achievement stamps, recent awards, the fact-key dedup ring, and
//! paused missions. The store persists it; the collector feeds it facts.
//! A ledger also serves as a pending delta (facts not yet saved), which
//! `merge` folds into a freshly re-read disk ledger without double counting.
const std = @import("std");
const rules = @import("rules.zig");
const model = @import("model.zig");

pub const FactKey = [16]u8;
pub const max_fact_keys = 1024;
pub const max_paused_missions = 16;

/// SHA-256(mission ‖ @tagName(kind) ‖ 0x00 ‖ subject), first 16 bytes.
pub fn factKey(mission: [16]u8, kind: rules.FactKind, subject: []const u8) FactKey {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&mission);
    hasher.update(@tagName(kind));
    hasher.update(&.{0});
    hasher.update(subject);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest[0..16].*;
}

pub const PausedMission = struct {
    session_id: model.Text(64) = .{},
    turn_id: u64 = 0,
    mission: [16]u8 = @splat(0),
};

const PausedRef = struct {
    session_id: model.Text(64) = .{},
    turn_id: u64 = 0,
};

pub const Ledger = struct {
    xp: u64 = 0,
    counters: rules.Counters = .{},
    streak: u32 = 0,
    /// Wall-clock ms each achievement unlocked, by `rules.AchievementId` order.
    unlocked: [rules.achievements.len]?i64 = @splat(null),
    /// Newest first.
    awards: [model.max_awards]model.Award = undefined,
    /// Fact key of each award (zero for awards read from disk); used by `merge`.
    award_keys: [model.max_awards]FactKey = undefined,
    award_count: u8 = 0,
    /// FIFO ring: `keys[(key_head + i) % max]` for i in 0..key_count, oldest first.
    keys: [max_fact_keys]FactKey = undefined,
    /// Kind of each key's fact; null for keys read from disk.
    key_kinds: [max_fact_keys]?rules.FactKind = undefined,
    key_head: u16 = 0,
    key_count: u16 = 0,
    paused: [max_paused_missions]PausedMission = undefined,
    paused_count: u8 = 0,
    /// Delta only: a failed call reset the streak, so `merge` replaces the
    /// older streak instead of extending it.
    streak_reset: bool = false,
    /// Delta only: paused missions finished here; `merge` drops them.
    forgotten: [max_paused_missions]PausedRef = undefined,
    forgotten_count: u8 = 0,

    pub fn contains(self: *const Ledger, key: FactKey) bool {
        return self.keyIndex(key) != null;
    }

    fn keyIndex(self: *const Ledger, key: FactKey) ?usize {
        var i: usize = 0;
        while (i < self.key_count) : (i += 1) {
            const slot = (self.key_head + i) % max_fact_keys;
            if (std.mem.eql(u8, &self.keys[slot], &key)) return slot;
        }
        return null;
    }

    /// The i-th key, oldest first.
    pub fn keyAt(self: *const Ledger, index: usize) FactKey {
        return self.keys[(self.key_head + index) % max_fact_keys];
    }

    fn kindAt(self: *const Ledger, index: usize) ?rules.FactKind {
        return self.key_kinds[(self.key_head + index) % max_fact_keys];
    }

    /// Appends a key, evicting the oldest when the ring is full.
    pub fn pushKey(self: *Ledger, key: FactKey, kind: ?rules.FactKind) void {
        if (self.key_count == max_fact_keys) {
            self.keys[self.key_head] = key;
            self.key_kinds[self.key_head] = kind;
            self.key_head = @intCast((self.key_head + 1) % max_fact_keys);
            return;
        }
        const slot = (self.key_head + self.key_count) % max_fact_keys;
        self.keys[slot] = key;
        self.key_kinds[slot] = kind;
        self.key_count += 1;
    }

    /// Prepends an award, dropping the oldest past `model.max_awards`.
    pub fn pushAward(self: *Ledger, award: model.Award, key: FactKey) void {
        const keep = @min(self.award_count, model.max_awards - 1);
        var i: usize = keep;
        while (i > 0) : (i -= 1) {
            self.awards[i] = self.awards[i - 1];
            self.award_keys[i] = self.award_keys[i - 1];
        }
        self.awards[0] = award;
        self.award_keys[0] = key;
        self.award_count = @intCast(keep + 1);
    }

    pub fn awardSlice(self: *const Ledger) []const model.Award {
        return self.awards[0..self.award_count];
    }

    /// Records one fact. False when `key` was already applied.
    pub fn apply(self: *Ledger, kind: rules.FactKind, key: FactKey, label: []const u8, wall_ms: i64) bool {
        if (self.contains(key)) return false;
        self.pushKey(key, kind);
        const xp = rules.xp_table.get(kind);
        self.xp +|= xp;
        bumpCounter(&self.counters, kind, 1);
        self.pushAward(.{ .kind = kind, .xp = xp, .label = .init(label), .at_ms = wall_ms }, key);
        return true;
    }

    pub fn noteToolOutcome(self: *Ledger, clean: bool) void {
        if (clean) {
            self.streak +|= 1;
        } else {
            self.streak = 0;
            self.streak_reset = true;
        }
    }

    /// Stamps achievements newly reached; returns how many.
    pub fn evaluate(self: *Ledger, turn: ?rules.TurnRecord, wall_ms: i64) u8 {
        const view: rules.Standing = .{ .counters = self.counters, .xp = self.xp, .streak = self.streak, .turn = turn };
        var count: u8 = 0;
        for (rules.achievements, 0..) |achievement, index| {
            if (self.unlocked[index] != null) continue;
            if (!achievement.reached(view)) continue;
            self.unlocked[index] = wall_ms;
            count += 1;
        }
        return count;
    }

    pub fn findPaused(self: *const Ledger, session_id: []const u8, turn_id: u64) ?[16]u8 {
        const index = self.pausedIndex(session_id, turn_id) orelse return null;
        return self.paused[index].mission;
    }

    fn pausedIndex(self: *const Ledger, session_id: []const u8, turn_id: u64) ?usize {
        // Stored ids are bounded; compare the same bounded prefix.
        const needle = model.Text(64).init(session_id);
        for (self.paused[0..self.paused_count], 0..) |*entry, index| {
            if (entry.turn_id == turn_id and std.mem.eql(u8, entry.session_id.slice(), needle.slice())) return index;
        }
        return null;
    }

    /// Remembers (or replaces) the mission of a paused turn; the oldest entry
    /// is evicted past `max_paused_missions`.
    pub fn rememberPaused(self: *Ledger, session_id: []const u8, turn_id: u64, mission: [16]u8) void {
        if (self.pausedIndex(session_id, turn_id)) |index| {
            self.paused[index].mission = mission;
            return;
        }
        if (self.paused_count == max_paused_missions) {
            std.mem.copyForwards(PausedMission, self.paused[0 .. max_paused_missions - 1], self.paused[1..max_paused_missions]);
            self.paused_count -= 1;
        }
        self.paused[self.paused_count] = .{ .session_id = .init(session_id), .turn_id = turn_id, .mission = mission };
        self.paused_count += 1;
    }

    pub fn forgetPaused(self: *Ledger, session_id: []const u8, turn_id: u64) void {
        if (self.pausedIndex(session_id, turn_id)) |index| {
            std.mem.copyForwards(PausedMission, self.paused[index .. self.paused_count - 1], self.paused[index + 1 .. self.paused_count]);
            self.paused_count -= 1;
        }
        const needle = model.Text(64).init(session_id);
        for (self.forgotten[0..self.forgotten_count]) |*entry| {
            if (entry.turn_id == turn_id and std.mem.eql(u8, entry.session_id.slice(), needle.slice())) return;
        }
        if (self.forgotten_count == max_paused_missions) {
            std.mem.copyForwards(PausedRef, self.forgotten[0 .. max_paused_missions - 1], self.forgotten[1..max_paused_missions]);
            self.forgotten_count -= 1;
        }
        self.forgotten[self.forgotten_count] = .{ .session_id = .init(session_id), .turn_id = turn_id };
        self.forgotten_count += 1;
    }

    /// Whether this ledger, used as a delta, holds anything worth saving.
    pub fn hasChanges(self: *const Ledger) bool {
        return self.hasFacts() or self.streak != 0 or self.streak_reset;
    }

    /// Whether the delta justifies creating the progress file; a streak
    /// alone does not.
    pub fn hasFacts(self: *const Ledger) bool {
        if (self.key_count != 0 or self.paused_count != 0 or self.forgotten_count != 0) return true;
        for (self.unlocked) |stamp| if (stamp != null) return true;
        return false;
    }

    /// Folds the delta `newer_local` into `self` (normally a freshly re-read
    /// disk ledger). Facts whose key `self` already holds are skipped, so two
    /// processes never count a fact twice.
    pub fn merge(self: *Ledger, newer_local: *const Ledger) void {
        var add_xp = newer_local.xp;
        var add = newer_local.counters;
        var skipped: [max_fact_keys]bool = @splat(false);
        var i: usize = 0;
        while (i < newer_local.key_count) : (i += 1) {
            const key = newer_local.keyAt(i);
            if (self.contains(key)) {
                skipped[i] = true;
                if (newer_local.kindAt(i)) |kind| {
                    add_xp -|= rules.xp_table.get(kind);
                    bumpCounter(&add, kind, -1);
                }
                continue;
            }
            self.pushKey(key, newer_local.kindAt(i));
        }
        self.xp +|= add_xp;
        inline for (@typeInfo(rules.Counters).@"struct".fields) |field| {
            @field(self.counters, field.name) +|= @field(add, field.name);
        }

        // Oldest first so the newest local award ends on top.
        var award_index: usize = newer_local.award_count;
        while (award_index > 0) {
            award_index -= 1;
            const key = newer_local.award_keys[award_index];
            if (wasSkipped(newer_local, &skipped, key)) continue;
            self.pushAward(newer_local.awards[award_index], key);
        }

        if (newer_local.streak_reset) {
            self.streak = newer_local.streak;
            self.streak_reset = true;
        } else {
            self.streak +|= newer_local.streak;
        }
        for (&self.unlocked, newer_local.unlocked) |*mine, theirs| {
            if (mine.* == null) mine.* = theirs;
        }
        for (newer_local.forgotten[0..newer_local.forgotten_count]) |*entry| {
            self.forgetPaused(entry.session_id.slice(), entry.turn_id);
        }
        for (newer_local.paused[0..newer_local.paused_count]) |*entry| {
            self.rememberPaused(entry.session_id.slice(), entry.turn_id, entry.mission);
        }
    }

    /// Fills the painter's standing; leaves `recovered_from` and
    /// `celebrated_ms` to the caller.
    pub fn standing(self: *const Ledger, out: *model.Standing) void {
        out.xp = self.xp;
        out.counters = self.counters;
        out.streak = self.streak;
        out.unlocked = self.unlocked;
        out.award_count = self.award_count;
        @memcpy(out.awards[0..self.award_count], self.awards[0..self.award_count]);
    }
};

fn wasSkipped(delta: *const Ledger, skipped: *const [max_fact_keys]bool, key: FactKey) bool {
    var i: usize = 0;
    while (i < delta.key_count) : (i += 1) {
        if (std.mem.eql(u8, &delta.keyAt(i), &key)) return skipped[i];
    }
    return false;
}

fn bumpCounter(counters: *rules.Counters, kind: rules.FactKind, comptime delta: comptime_int) void {
    const field: *u64 = switch (kind) {
        .test_fixed => &counters.tests_fixed,
        .stage_cleared => &counters.stages_cleared,
        .file_committed => &counters.files_committed,
        .turn_completed => &counters.turns_completed,
        .approval_granted => &counters.approvals_granted,
    };
    if (delta > 0) field.* +|= delta else field.* -|= -delta;
}

const testing = std.testing;

fn testKey(n: u32) FactKey {
    var mission: [16]u8 = @splat(0);
    std.mem.writeInt(u32, mission[0..4], n, .little);
    return factKey(mission, .file_committed, "x");
}

test "duplicate fact key is a no-op" {
    var ledger: Ledger = .{};
    const key = testKey(1);
    try testing.expect(ledger.apply(.test_fixed, key, "make test", 5));
    try testing.expect(!ledger.apply(.test_fixed, key, "make test", 6));
    try testing.expectEqual(@as(u64, 50), ledger.xp);
    try testing.expectEqual(@as(u64, 1), ledger.counters.tests_fixed);
    try testing.expectEqual(@as(u8, 1), ledger.award_count);
    try testing.expectEqualStrings("make test", ledger.awards[0].label.slice());
}

test "fact keys are a fifo ring of 1024" {
    var ledger: Ledger = .{};
    for (0..max_fact_keys + 5) |n| try testing.expect(ledger.apply(.file_committed, testKey(@intCast(n)), "f", 0));
    try testing.expectEqual(@as(u16, max_fact_keys), ledger.key_count);
    for (0..5) |n| try testing.expect(!ledger.contains(testKey(@intCast(n))));
    try testing.expect(ledger.contains(testKey(5)));
    try testing.expect(ledger.contains(testKey(max_fact_keys + 4)));
    try testing.expectEqualSlices(u8, &testKey(5), &ledger.keyAt(0));
    // An evicted key may be applied again.
    try testing.expect(ledger.apply(.file_committed, testKey(0), "f", 0));
}

test "streak and achievements unlock once" {
    var ledger: Ledger = .{};
    for (0..9) |_| ledger.noteToolOutcome(true);
    try testing.expectEqual(@as(u8, 0), ledger.evaluate(null, 1));
    ledger.noteToolOutcome(true);
    try testing.expectEqual(@as(u8, 1), ledger.evaluate(null, 2));
    try testing.expectEqual(@as(?i64, 2), ledger.unlocked[@intFromEnum(rules.AchievementId.steady_hands)]);
    ledger.noteToolOutcome(false);
    try testing.expectEqual(@as(u32, 0), ledger.streak);
    for (0..10) |_| ledger.noteToolOutcome(true);
    try testing.expectEqual(@as(u8, 0), ledger.evaluate(null, 3));
    try testing.expectEqual(@as(?i64, 2), ledger.unlocked[@intFromEnum(rules.AchievementId.steady_hands)]);
    try testing.expectEqual(@as(u8, 1), ledger.evaluate(.{ .tool_calls = 3 }, 4));
    try testing.expectEqual(@as(u8, 0), ledger.evaluate(.{ .tool_calls = 3 }, 5));
}

test "paused missions are bounded and keyed by session and turn" {
    var ledger: Ledger = .{};
    for (0..max_paused_missions + 1) |n| ledger.rememberPaused("s", n, @splat(@intCast(n)));
    try testing.expectEqual(@as(u8, max_paused_missions), ledger.paused_count);
    try testing.expect(ledger.findPaused("s", 0) == null);
    try testing.expectEqual(@as(u8, 16), ledger.findPaused("s", 16).?[0]);
    try testing.expect(ledger.findPaused("t", 16) == null);
    ledger.forgetPaused("s", 16);
    try testing.expect(ledger.findPaused("s", 16) == null);
    try testing.expectEqual(@as(u8, 1), ledger.forgotten_count);
}

test "merge of two pending deltas against one disk ledger sums without double counting" {
    var disk: Ledger = .{};
    _ = disk.apply(.turn_completed, testKey(100), "", 0);
    disk.streak = 3;

    var a: Ledger = .{};
    var b: Ledger = .{};
    const shared = testKey(1);
    try testing.expect(a.apply(.test_fixed, shared, "make test", 1));
    try testing.expect(a.apply(.file_committed, testKey(2), "a.zig", 2));
    a.noteToolOutcome(true);
    a.rememberPaused("s", 7, @splat(1));
    try testing.expect(b.apply(.test_fixed, shared, "make test", 3));
    try testing.expect(b.apply(.approval_granted, testKey(3), "shell", 4));
    b.noteToolOutcome(false);
    b.noteToolOutcome(true);
    b.forgetPaused("s", 7);
    _ = b.evaluate(null, 9);

    disk.merge(&a);
    disk.merge(&b);
    try testing.expectEqual(@as(u64, 10 + 50 + 2 + 5), disk.xp);
    try testing.expectEqual(@as(u64, 1), disk.counters.tests_fixed);
    try testing.expectEqual(@as(u64, 1), disk.counters.files_committed);
    try testing.expectEqual(@as(u64, 1), disk.counters.approvals_granted);
    try testing.expectEqual(@as(u64, 1), disk.counters.turns_completed);
    try testing.expectEqual(@as(u16, 4), disk.key_count);
    try testing.expectEqual(@as(u8, 4), disk.award_count);
    try testing.expectEqualStrings("shell", disk.awards[0].label.slice());
    try testing.expectEqual(@as(u32, 1), disk.streak);
    try testing.expect(disk.findPaused("s", 7) == null);
    try testing.expectEqual(@as(?i64, 9), disk.unlocked[@intFromEnum(rules.AchievementId.first_green)]);

    // Merging the same delta again changes nothing.
    disk.merge(&a);
    try testing.expectEqual(@as(u64, 67), disk.xp);
}
