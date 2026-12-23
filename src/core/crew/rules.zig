//! The `/crew` reward rules: the one XP table, the level curve, the one
//! achievement table, and the test-runner classifier. XP comes only from
//! host-observed facts (exit codes, planner checklist states, committed file
//! handoffs, typed turn outcomes, accepted approvals), never model text.
const std = @import("std");

pub const FactKind = enum {
    /// A test command that failed earlier in the same root turn now exits 0.
    test_fixed,
    /// The intent planner marked a checklist step done.
    stage_cleared,
    /// reirin committed a root file edit (not a git commit).
    file_committed,
    /// The root turn finished with outcome `completed`.
    turn_completed,
    /// A permission request was accepted with once or always.
    approval_granted,
};

/// XP per fact. The single source of truth for awards.
pub const xp_table = std.enums.EnumArray(FactKind, u32).init(.{
    .test_fixed = 50,
    .stage_cleared = 15,
    .file_committed = 2,
    .turn_completed = 10,
    .approval_granted = 5,
});

/// Distinct committed files that award XP within one turn.
pub const max_file_awards_per_turn: u32 = 10;
pub const max_level: u32 = 99;

/// Total XP needed to reach `level`: 100·(L−1) + 25·(L−1)·(L−2).
pub fn threshold(level: u32) u64 {
    const l: u64 = @max(level, 1);
    return 100 * (l - 1) + 25 * (l - 1) * (l -| 2);
}

pub fn levelFor(xp: u64) u32 {
    var level: u32 = 1;
    while (level < max_level and xp >= threshold(level + 1)) level += 1;
    return level;
}

pub const Progress = struct {
    level: u32,
    /// XP earned inside the current level.
    into: u64,
    /// XP the current level spans; 0 at the cap.
    span: u64,
};

pub fn progress(xp: u64) Progress {
    const level = levelFor(xp);
    if (level >= max_level) return .{ .level = level, .into = 0, .span = 0 };
    const low = threshold(level);
    return .{ .level = level, .into = xp - low, .span = threshold(level + 1) - low };
}

pub const AchievementId = enum {
    first_green,
    bug_squasher,
    steady_hands,
    flawless,
    full_clear,
    trusted,
    promotion,
};

/// Lifetime counters and per-turn facts an achievement may read.
pub const Counters = struct {
    tests_fixed: u64 = 0,
    stages_cleared: u64 = 0,
    files_committed: u64 = 0,
    turns_completed: u64 = 0,
    approvals_granted: u64 = 0,
};

/// What `unlocked` sees after a fact or turn end.
pub const Standing = struct {
    counters: Counters = .{},
    xp: u64 = 0,
    /// Consecutive clean root tool calls.
    streak: u32 = 0,
    /// Set only when evaluating a completed turn.
    turn: ?TurnRecord = null,
};

pub const TurnRecord = struct {
    tool_calls: u32 = 0,
    failed_tools: u32 = 0,
    checklist_steps: u32 = 0,
    checklist_done: u32 = 0,
};

pub const Achievement = struct {
    id: AchievementId,
    /// Stable persisted id.
    key: []const u8,
    /// Existing ui_crew catalog identifiers; consumers choose their own locale.
    name_id: []const u8,
    condition_id: []const u8,
    reached: *const fn (Standing) bool,
};

/// The single achievement table.
pub const achievements = [_]Achievement{
    .{ .id = .first_green, .key = "first_green", .name_id = "ach_first_green", .condition_id = "ach_condition_first_green", .reached = struct {
        fn f(s: Standing) bool {
            return s.counters.tests_fixed >= 1;
        }
    }.f },
    .{ .id = .bug_squasher, .key = "bug_squasher", .name_id = "ach_bug_squasher", .condition_id = "ach_condition_bug_squasher", .reached = struct {
        fn f(s: Standing) bool {
            return s.counters.tests_fixed >= 5;
        }
    }.f },
    .{ .id = .steady_hands, .key = "steady_hands", .name_id = "ach_steady_hands", .condition_id = "ach_condition_steady_hands", .reached = struct {
        fn f(s: Standing) bool {
            return s.streak >= 10;
        }
    }.f },
    .{ .id = .flawless, .key = "flawless", .name_id = "ach_flawless", .condition_id = "ach_condition_flawless", .reached = struct {
        fn f(s: Standing) bool {
            const turn = s.turn orelse return false;
            return turn.tool_calls >= 3 and turn.failed_tools == 0;
        }
    }.f },
    .{ .id = .full_clear, .key = "full_clear", .name_id = "ach_full_clear", .condition_id = "ach_condition_full_clear", .reached = struct {
        fn f(s: Standing) bool {
            const turn = s.turn orelse return false;
            return turn.checklist_steps >= 3 and turn.checklist_done == turn.checklist_steps;
        }
    }.f },
    .{ .id = .trusted, .key = "trusted", .name_id = "ach_trusted", .condition_id = "ach_condition_trusted", .reached = struct {
        fn f(s: Standing) bool {
            return s.counters.approvals_granted >= 10;
        }
    }.f },
    .{ .id = .promotion, .key = "promotion", .name_id = "ach_promotion", .condition_id = "ach_condition_promotion", .reached = struct {
        fn f(s: Standing) bool {
            return levelFor(s.xp) >= 5;
        }
    }.f },
};

comptime {
    for (std.enums.values(AchievementId), 0..) |id, index| {
        if (achievements[index].id != id) @compileError("achievement table out of enum order");
    }
}

pub fn achievementByKey(key: []const u8) ?AchievementId {
    for (achievements) |item| if (std.mem.eql(u8, item.key, key)) return item.id;
    return null;
}

/// Test-runner command prefixes, matched on whole tokens.
const test_runners = [_][]const u8{
    "zig build test", "zig test",     "cargo test",       "cargo nextest",
    "go test",        "pytest",       "python -m pytest", "python3 -m pytest",
    "npm test",       "npm run test", "pnpm test",        "pnpm run test",
    "yarn test",      "bun test",     "deno test",        "npx jest",
    "npx vitest",     "jest",         "vitest",           "mocha",
    "rspec",          "make test",    "make check",       "ctest",
    "mvn test",       "gradle test",  "./gradlew test",   "dotnet test",
    "mix test",       "phpunit",      "tox",
};

pub const max_command_bytes = 256;

/// Collapses whitespace runs to one space and trims; null when the result
/// would exceed `max_command_bytes`. Writes into `buf`.
pub fn normalizeCommand(buf: *[max_command_bytes]u8, command: []const u8) ?[]const u8 {
    var len: usize = 0;
    var pending_space = false;
    for (command) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
            pending_space = len > 0;
            continue;
        }
        if (pending_space) {
            if (len == buf.len) return null;
            buf[len] = ' ';
            len += 1;
            pending_space = false;
        }
        if (len == buf.len) return null;
        buf[len] = byte;
        len += 1;
    }
    return buf[0..len];
}

/// True when a normalized command runs a known test runner, after leading
/// `VAR=value` assignments, `env`, and one `cd <dir> &&` are skipped.
pub fn isTestCommand(normalized: []const u8) bool {
    var rest = normalized;
    if (std.mem.startsWith(u8, rest, "cd ")) {
        const join = std.mem.find(u8, rest, " && ") orelse return false;
        if (std.mem.findScalar(u8, rest[3..join], ' ') != null) return false;
        rest = rest[join + 4 ..];
    }
    while (true) {
        if (std.mem.startsWith(u8, rest, "env ")) {
            rest = rest[4..];
            continue;
        }
        const space = std.mem.findScalar(u8, rest, ' ') orelse break;
        const token = rest[0..space];
        const eq = std.mem.findScalar(u8, token, '=') orelse break;
        if (eq == 0) break;
        rest = rest[space + 1 ..];
    }
    for (test_runners) |runner| {
        if (!std.mem.startsWith(u8, rest, runner)) continue;
        if (rest.len == runner.len or rest[runner.len] == ' ') return true;
    }
    return false;
}

const testing = std.testing;

test "level curve thresholds and boundaries" {
    const expected = [_]u64{ 0, 100, 250, 450, 700, 1000, 1350, 1750, 2200, 2700 };
    for (expected, 1..) |value, level| try testing.expectEqual(value, threshold(@intCast(level)));
    try testing.expectEqual(@as(u32, 1), levelFor(0));
    try testing.expectEqual(@as(u32, 1), levelFor(99));
    try testing.expectEqual(@as(u32, 2), levelFor(100));
    try testing.expectEqual(@as(u32, 2), levelFor(249));
    try testing.expectEqual(@as(u32, 3), levelFor(250));
    try testing.expectEqual(@as(u32, 10), levelFor(2700));
    try testing.expectEqual(max_level, levelFor(std.math.maxInt(u64)));
    const p = progress(1240);
    try testing.expectEqual(@as(u32, 6), p.level);
    try testing.expectEqual(@as(u64, 240), p.into);
    try testing.expectEqual(@as(u64, 350), p.span);
    try testing.expectEqual(@as(u64, 0), progress(std.math.maxInt(u64)).span);
}

test "test command classifier" {
    var buf: [max_command_bytes]u8 = undefined;
    const yes = [_][]const u8{ "make test", "  zig   build test -Doptimize=ReleaseSafe", "cd pkg && cargo test", "FOO=1 BAR=2 pytest -k x", "env CI=1 bun test", "npm run test", "./gradlew test" };
    for (yes) |command| try testing.expect(isTestCommand(normalizeCommand(&buf, command).?));
    const no = [_][]const u8{ "echo pytest", "grep test", "make", "make tests", "cd a b && make test", "jesting", "ls && make test" };
    for (no) |command| try testing.expect(!isTestCommand(normalizeCommand(&buf, command).?));
    try testing.expect(normalizeCommand(&buf, "x" ** 300) == null);
}
