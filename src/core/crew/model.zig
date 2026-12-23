//! Plain value types shared by the `/crew` producers (roster projection,
//! ledger) and the painter. Everything is fixed-capacity and copyable, so a
//! frame can hold a consistent picture without locks or allocation.
const std = @import("std");
const rules = @import("rules.zig");

pub const State = enum { idle, thinking, tool, awaiting, failed, done, off };
pub const Room = enum { library, workshop, terminal_lab, approval_desk, planning_board, bullpen };
pub const Kind = enum { main, planner, subagent_named, subagent_run };
/// Which tool family the employee is using; selects the badge glyph.
pub const ToolFamily = enum { none, read, edit, command, delegate, ask };

pub const max_employees = 24;
pub const max_stages = 16;
pub const max_awards = 20;

pub fn Text(comptime capacity: usize) type {
    return struct {
        buf: [capacity]u8 = undefined,
        len: u16 = 0,

        const Self = @This();

        /// Copies at most `capacity` bytes, cutting only at a UTF-8 boundary.
        pub fn set(self: *Self, value: []const u8) void {
            var end = @min(value.len, capacity);
            while (end > 0 and end < value.len and (value[end] & 0xC0) == 0x80) end -= 1;
            @memcpy(self.buf[0..end], value[0..end]);
            self.len = @intCast(end);
        }

        pub fn init(value: []const u8) Self {
            var self: Self = .{};
            self.set(value);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

pub const Employee = struct {
    kind: Kind,
    /// Stable view key: "main", "planner", "agent:<name>", "run:<ordinal>".
    key: Text(72) = .{},
    /// Display name; raw, the painter makes it terminal-safe.
    name: Text(32) = .{},
    state: State = .idle,
    room: Room = .bullpen,
    tool: ToolFamily = .none,
    /// Tool name plus target, or a short status; raw.
    activity: Text(96) = .{},
    /// Progress-graph color slot for subagents (0 = neutral).
    color_slot: u8 = 0,
    /// Awake-clock ms when `room` last changed; walk tween anchor.
    moved_ms: i64 = 0,
    /// Room before the last move (walk origin).
    from_room: Room = .bullpen,
    /// Delegated task or mission goal of the current work; raw.
    task: Text(96) = .{},
    /// Latest one-line progress or output sentence of the current work; raw.
    latest: Text(160) = .{},
    /// Wall-clock ms when the current work started; 0 when unknown.
    started_ms: i64 = 0,
    /// Wall-clock ms when the work ended; 0 while running or unknown.
    ended_ms: i64 = 0,
    /// Finished tool calls (steps) of the current work and the failed subset.
    steps: u32 = 0,
    failed_steps: u32 = 0,
    /// Tokens of the current work; 0 when unknown.
    tokens: u64 = 0,
};

pub const Roster = struct {
    items: [max_employees]Employee = undefined,
    len: u8 = 0,
    /// Employees not shown because the roster is full.
    hidden: u16 = 0,

    pub fn slice(self: *const Roster) []const Employee {
        return self.items[0..self.len];
    }

    pub fn append(self: *Roster, employee: Employee) void {
        if (self.len == max_employees) {
            self.hidden +|= 1;
            return;
        }
        self.items[self.len] = employee;
        self.len += 1;
    }

    pub fn indexOfKey(self: *const Roster, key: []const u8) ?u8 {
        for (self.slice(), 0..) |item, index| if (std.mem.eql(u8, item.key.slice(), key)) return @intCast(index);
        return null;
    }
};

pub const StageState = enum { cleared, in_progress, pending, blocked };

pub const Stage = struct {
    key: Text(32) = .{},
    label: Text(64) = .{},
    state: StageState = .pending,
};

/// The current (or last) root turn as a mission.
pub const Mission = struct {
    active: bool = false,
    /// Planner goal; empty when there is no checklist.
    goal: Text(64) = .{},
    stages: [max_stages]Stage = undefined,
    stage_count: u8 = 0,
    started_ms: i64 = 0,
    /// XP awarded by facts of this mission so far.
    xp: u32 = 0,
    tool_calls: u32 = 0,
    failed_tools: u32 = 0,
    tests_fixed: u32 = 0,
    stages_cleared: u32 = 0,
    files_committed: u32 = 0,
    approvals: u32 = 0,

    pub fn stageSlice(self: *const Mission) []const Stage {
        return self.stages[0..self.stage_count];
    }
};

pub const Award = struct {
    kind: rules.FactKind,
    xp: u32,
    /// Raw subject label (command, step label, path); painter sanitizes.
    label: Text(80) = .{},
    at_ms: i64 = 0,
};

pub const Unlock = struct {
    id: rules.AchievementId,
    at_ms: i64,
};

/// Project progress as the painter sees it.
pub const Standing = struct {
    xp: u64 = 0,
    counters: rules.Counters = .{},
    streak: u32 = 0,
    unlocked: [rules.achievements.len]?i64 = @splat(null),
    /// Newest first.
    awards: [max_awards]Award = undefined,
    award_count: u8 = 0,
    /// Set when the progress file was unreadable and moved aside; raw path.
    recovered_from: Text(128) = .{},
    /// Awake-clock ms of the latest level-up or unlock, for the cheer effect.
    celebrated_ms: ?i64 = null,

    pub fn awardSlice(self: *const Standing) []const Award {
        return self.awards[0..self.award_count];
    }
};

/// Side-service summary for the status row.
pub const Services = struct {
    turn_running: bool = false,
    planner: State = .off,
};

/// Everything one frame paints.
pub const Picture = struct {
    roster: Roster = .{},
    mission: Mission = .{},
    standing: Standing = .{},
    services: Services = .{},
    /// A prompt waits on the user; the view shows the approval banner.
    awaiting_user: bool = false,
    /// Wall-clock ms used for elapsed times.
    now_wall_ms: i64 = 0,
};

test "text copies at utf-8 boundaries" {
    var text = Text(4).init("ab✓");
    try std.testing.expectEqualStrings("ab", text.slice());
    text.set("abcd");
    try std.testing.expectEqualStrings("abcd", text.slice());
}
