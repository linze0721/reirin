//! `/crew` progress persistence: one private JSON file per workspace at
//! `~/.reirin/crew/<sha256hex(normalizeWorkspaceRoot(root))>.json`.
//! Reads never create anything; an unreadable file is renamed aside to
//! `<name>.corrupt-<wall ms>` and the project restarts at level 1. Writes take
//! the advisory lock `<hex>.lock`, re-read the file, merge the pending delta
//! (fact keys on disk are skipped), and publish with `durableReplaceVerified`.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const session_store_paths = @import("../session/session_store_paths.zig");
const rules = @import("rules.zig");
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");

const Allocator = std.mem.Allocator;
const Ledger = ledger_mod.Ledger;

pub const schema_version = 1;
pub const max_file_bytes = 128 * 1024;
const max_label_bytes = 80;
const max_session_id_bytes = 64;
const lock_deadline_ms = 500;
const dir_name = "crew";

/// "<64 lowercase hex>.json".
pub fn fileName(workspace_root: []const u8) [69]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(session_store_paths.normalizeWorkspaceRoot(workspace_root), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower) ++ ".json".*;
}

fn lockName(workspace_root: []const u8) [69]u8 {
    var name = fileName(workspace_root);
    @memcpy(name[64..], ".lock");
    return name;
}

pub const LoadResult = struct {
    ledger: Ledger,
    /// Owned absolute path of the moved-aside unreadable file.
    recovered_from: ?[]u8 = null,

    pub fn deinit(self: *LoadResult, alloc: Allocator) void {
        if (self.recovered_from) |path| mem_utils.free(alloc, path);
        self.recovered_from = null;
    }
};

pub const SaveResult = struct {
    /// Owned absolute path of a file moved aside while saving.
    recovered_from: ?[]u8 = null,
    /// False when nothing was written: no file exists yet and the delta
    /// holds no fact (a streak alone never creates the file).
    written: bool = false,

    pub fn deinit(self: *SaveResult, alloc: Allocator) void {
        if (self.recovered_from) |path| mem_utils.free(alloc, path);
        self.recovered_from = null;
    }
};

/// Missing home, profile, directory, or file → fresh ledger, nothing created.
pub fn load(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !LoadResult {
    var result: LoadResult = .{ .ledger = .{} };
    var dir = (try openCrewDir(home_dir)) orelse return result;
    defer dir.close();
    const name = fileName(workspace_root);
    switch (try readLedger(alloc, dir.dir, &name, workspace_root, &result.ledger)) {
        .missing, .ok => return result,
        .invalid => {},
    }
    // Re-check under the lock so a concurrent writer's file is never moved aside.
    var lock = try io_mod.acquireTimedAdvisoryLock(&dir, &lockName(workspace_root), lock_deadline_ms);
    defer lock.release();
    result.ledger = .{};
    switch (try readLedger(alloc, dir.dir, &name, workspace_root, &result.ledger)) {
        .missing, .ok => return result,
        .invalid => {
            result.ledger = .{};
            result.recovered_from = try moveAside(alloc, home_dir, dir.dir, &name);
            return result;
        },
    }
}

/// Folds `pending` into the file under the lock. `merged` receives the
/// resulting project ledger (disk state plus `pending`).
pub fn save(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    pending: *const Ledger,
    merged: *Ledger,
    lock_timeout_ms: u64,
) !SaveResult {
    const name = fileName(workspace_root);
    if (!pending.hasFacts() and !try fileExists(home_dir, &name)) {
        merged.* = .{};
        merged.merge(pending);
        return .{};
    }
    var dir = try openCrewDirForWrite(home_dir);
    defer dir.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&dir, &lockName(workspace_root), lock_timeout_ms);
    defer lock.release();

    var result: SaveResult = .{};
    errdefer result.deinit(alloc);
    merged.* = .{};
    switch (try readLedger(alloc, dir.dir, &name, workspace_root, merged)) {
        .missing, .ok => {},
        .invalid => {
            merged.* = .{};
            result.recovered_from = try moveAside(alloc, home_dir, dir.dir, &name);
        },
    }
    merged.merge(pending);
    // Delta bookkeeping never belongs to the project ledger.
    merged.streak_reset = false;
    merged.forgotten_count = 0;

    const bytes = try encode(alloc, merged, workspace_root);
    defer mem_utils.free(alloc, bytes);
    try io_mod.durableReplaceVerified(alloc, &dir, &name, bytes);
    result.written = true;
    return result;
}

fn fileExists(home_dir: []const u8, name: []const u8) !bool {
    var dir = (try openCrewDir(home_dir)) orelse return false;
    defer dir.close();
    _ = dir.dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn checkPrivateDir(dir: std.Io.Dir) !void {
    if (comptime builtin.os.tag == .windows) return;
    if ((try dir.stat(io_mod.getIo())).permissions.toMode() & 0o777 != 0o700) return error.CrewPathUnsafe;
}

/// Opens `<home>/.reirin/crew` without creating anything; null when missing.
fn openCrewDir(home_dir: []const u8) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home = std.Io.Dir.openDirAbsolute(zio, home_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer home.close(zio);
    var profile = home.openDir(zio, profile_paths.root_dir_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer profile.close(zio);
    try checkPrivateDir(profile);
    var crew = profile.openDir(zio, dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer crew.close(zio);
    try checkPrivateDir(crew);
    return .{ .dir = crew };
}

/// Opens `<home>/.reirin/crew`, creating the private directories as needed.
fn openCrewDirForWrite(home_dir: []const u8) !io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    // Iterable: creating `.reirin` syncs this handle, and Linux cannot fsync O_PATH.
    var home = try std.Io.Dir.openDirAbsolute(zio, home_dir, .{ .iterate = true });
    defer home.close(zio);
    var profile = home.openDir(zio, profile_paths.root_dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const created = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home, profile_paths.root_dir_name);
            break :blk created.dir;
        },
        else => return err,
    };
    defer profile.close(zio);
    try checkPrivateDir(profile);
    return io_mod.openOrCreateVerifiedPrivateDirFromDir(profile, dir_name);
}

fn moveAside(alloc: Allocator, home_dir: []const u8, dir: std.Io.Dir, name: []const u8) ![]u8 {
    var aside_buf: [128]u8 = undefined;
    const aside = try std.fmt.bufPrint(&aside_buf, "{s}.corrupt-{d}", .{ name, io_mod.milliTimestamp() });
    try dir.rename(name, dir, aside, io_mod.getIo());
    return std.fs.path.join(alloc, &.{ home_dir, profile_paths.root_dir_name, dir_name, aside });
}

const ReadOutcome = enum { missing, ok, invalid };

/// Reads and validates the file into `out`. IO failures other than a
/// missing file are errors; anything unreadable as a ledger is `.invalid`.
fn readLedger(alloc: Allocator, dir: std.Io.Dir, name: []const u8, workspace_root: []const u8, out: *Ledger) !ReadOutcome {
    const zio = io_mod.getIo();
    const path_stat = dir.statFile(zio, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    if (path_stat.kind != .file) return .invalid;
    var file = io_mod.openFileNoFollow(dir, name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop, error.IsDir => return .invalid,
        else => return err,
    };
    defer file.close(zio);
    const stat = try file.stat(zio);
    if (stat.kind != .file or stat.nlink != 1 or stat.size > max_file_bytes) return .invalid;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o600) return .invalid;
    }
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => return .invalid,
        else => return err,
    };
    defer mem_utils.free(alloc, bytes);
    decode(alloc, bytes, workspace_root, out) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };
    return .ok;
}

const FileAchievement = struct { id: rules.AchievementId, unlocked_at_ms: i64 };
const FileAward = struct { kind: rules.FactKind, xp: u32, label: []const u8, at_ms: i64 };
const FileMission = struct { session_id: []const u8, turn_id: u64, mission: []const u8 };
const FileLedger = struct {
    schema_version: u32,
    workspace_root: []const u8,
    xp: u64,
    counters: rules.Counters,
    streak: u32,
    achievements: []const FileAchievement,
    recent_awards: []const FileAward,
    missions: []const FileMission,
    fact_keys: []const []const u8,
};

fn decodeHex(comptime n: usize, text: []const u8) ![n]u8 {
    if (text.len != n * 2) return error.InvalidCrewLedger;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.InvalidCrewLedger,
    };
    var out: [n]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, text);
    return out;
}

fn decode(alloc: Allocator, bytes: []const u8, workspace_root: []const u8, out: *Ledger) !void {
    const parsed = try std.json.parseFromSlice(FileLedger, alloc, bytes, .{});
    defer parsed.deinit();
    const file = parsed.value;
    if (file.schema_version != schema_version) return error.InvalidCrewLedger;
    if (!std.mem.eql(u8, file.workspace_root, session_store_paths.normalizeWorkspaceRoot(workspace_root))) return error.InvalidCrewLedger;
    if (file.recent_awards.len > model.max_awards or
        file.missions.len > ledger_mod.max_paused_missions or
        file.fact_keys.len > ledger_mod.max_fact_keys or
        file.achievements.len > rules.achievements.len)
    {
        return error.InvalidCrewLedger;
    }

    out.* = .{ .xp = file.xp, .counters = file.counters, .streak = file.streak };
    for (file.achievements) |entry| {
        const slot = &out.unlocked[@intFromEnum(entry.id)];
        if (slot.* != null) return error.InvalidCrewLedger;
        slot.* = entry.unlocked_at_ms;
    }
    var index = file.recent_awards.len;
    while (index > 0) {
        index -= 1;
        const award = file.recent_awards[index];
        if (award.label.len > max_label_bytes) return error.InvalidCrewLedger;
        out.pushAward(.{ .kind = award.kind, .xp = award.xp, .label = .init(award.label), .at_ms = award.at_ms }, @splat(0));
    }
    for (file.missions) |entry| {
        if (entry.session_id.len > max_session_id_bytes) return error.InvalidCrewLedger;
        if (out.findPaused(entry.session_id, entry.turn_id) != null) return error.InvalidCrewLedger;
        out.rememberPaused(entry.session_id, entry.turn_id, try decodeHex(16, entry.mission));
    }
    for (file.fact_keys) |text| {
        const key = try decodeHex(16, text);
        if (out.contains(key)) return error.InvalidCrewLedger;
        out.pushKey(key, null);
    }
}

fn encode(alloc: Allocator, ledger: *const Ledger, workspace_root: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    var achievements: std.ArrayList(FileAchievement) = .empty;
    for (ledger.unlocked, 0..) |stamp, index| {
        if (stamp) |at| try achievements.append(arena, .{ .id = @enumFromInt(index), .unlocked_at_ms = at });
    }
    const awards = try arena.alloc(FileAward, ledger.award_count);
    for (awards, ledger.awardSlice()) |*entry, *award| {
        entry.* = .{ .kind = award.kind, .xp = award.xp, .label = award.label.slice(), .at_ms = award.at_ms };
    }
    const missions = try arena.alloc(FileMission, ledger.paused_count);
    for (missions, ledger.paused[0..ledger.paused_count]) |*entry, *paused| {
        const hex = try arena.dupe(u8, &std.fmt.bytesToHex(paused.mission, .lower));
        entry.* = .{ .session_id = paused.session_id.slice(), .turn_id = paused.turn_id, .mission = hex };
    }
    const keys = try arena.alloc([]const u8, ledger.key_count);
    for (keys, 0..) |*entry, index| {
        entry.* = try arena.dupe(u8, &std.fmt.bytesToHex(ledger.keyAt(index), .lower));
    }
    const file: FileLedger = .{
        .schema_version = schema_version,
        .workspace_root = session_store_paths.normalizeWorkspaceRoot(workspace_root),
        .xp = ledger.xp,
        .counters = ledger.counters,
        .streak = ledger.streak,
        .achievements = achievements.items,
        .recent_awards = awards,
        .missions = missions,
        .fact_keys = keys,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try std.json.Stringify.value(file, .{}, &out.writer);
    try out.writer.writeByte('\n');
    if (out.written().len > max_file_bytes) return error.CrewLedgerTooLarge;
    return out.toOwnedSlice();
}

const testing = std.testing;

const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,

    fn init() !TestHome {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
        return .{ .tmp = tmp, .home = home };
    }

    fn deinit(self: *TestHome) void {
        testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn crewDir(self: *TestHome) !std.Io.Dir {
        return self.tmp.dir.openDir(io_mod.getIo(), ".reirin/crew", .{ .iterate = true });
    }

    fn writeRaw(self: *TestHome, root: []const u8, bytes: []const u8, mode: std.posix.mode_t) !void {
        var dir = try openCrewDirForWrite(self.home);
        defer dir.close();
        const name = fileName(root);
        try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = &name, .data = bytes, .flags = .{ .permissions = io_mod.private_file_permissions } });
        if (comptime builtin.os.tag != .windows) try dir.dir.setFilePermissions(io_mod.getIo(), &name, .fromMode(mode), .{});
    }

    fn countEntries(self: *TestHome, prefix: []const u8) !usize {
        var dir = try self.crewDir();
        defer dir.close(io_mod.getIo());
        var it = dir.iterate();
        var count: usize = 0;
        while (try it.next(io_mod.getIo())) |entry| {
            if (std.mem.startsWith(u8, entry.name, prefix)) count += 1;
        }
        return count;
    }
};

fn testKey(n: u8) ledger_mod.FactKey {
    return ledger_mod.factKey(@splat(n), .file_committed, "f");
}

test "missing file loads level 1 and creates nothing" {
    var home = try TestHome.init();
    defer home.deinit();
    var result = try load(testing.allocator, home.home, "/w/repo");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), result.ledger.xp);
    try testing.expectEqual(@as(u32, 1), rules.levelFor(result.ledger.xp));
    try testing.expect(result.recovered_from == null);
    try testing.expectError(error.FileNotFound, home.tmp.dir.statFile(io_mod.getIo(), ".reirin", .{}));

    // A streak-only delta never creates the file either.
    var pending: Ledger = .{};
    pending.noteToolOutcome(true);
    var merged: Ledger = undefined;
    var saved = try save(testing.allocator, home.home, "/w/repo", &pending, &merged, lock_deadline_ms);
    defer saved.deinit(testing.allocator);
    try testing.expect(!saved.written);
    try testing.expectError(error.FileNotFound, home.tmp.dir.statFile(io_mod.getIo(), ".reirin", .{}));
}

test "save and load round trip" {
    var home = try TestHome.init();
    defer home.deinit();
    var pending: Ledger = .{};
    _ = pending.apply(.test_fixed, testKey(1), "make \"test\"\n", 11);
    _ = pending.apply(.file_committed, testKey(2), "src/ü.zig", 12);
    pending.noteToolOutcome(true);
    pending.noteToolOutcome(true);
    pending.rememberPaused("session-1", 7, @splat(0xab));
    _ = pending.evaluate(null, 13);
    var merged: Ledger = undefined;
    var saved = try save(testing.allocator, home.home, "/w/repo/", &pending, &merged, lock_deadline_ms);
    defer saved.deinit(testing.allocator);
    try testing.expect(saved.written);
    try testing.expectEqual(@as(u64, 52), merged.xp);

    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    const stat = try crew.statFile(io_mod.getIo(), &fileName("/w/repo"), .{});
    if (comptime builtin.os.tag != .windows) try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);

    var loaded = try load(testing.allocator, home.home, "/w/repo");
    defer loaded.deinit(testing.allocator);
    const ledger = &loaded.ledger;
    try testing.expect(loaded.recovered_from == null);
    try testing.expectEqual(@as(u64, 52), ledger.xp);
    try testing.expectEqual(@as(u64, 1), ledger.counters.tests_fixed);
    try testing.expectEqual(@as(u64, 1), ledger.counters.files_committed);
    try testing.expectEqual(@as(u32, 2), ledger.streak);
    try testing.expectEqual(@as(?i64, 13), ledger.unlocked[@intFromEnum(rules.AchievementId.first_green)]);
    try testing.expectEqual(@as(u8, 2), ledger.award_count);
    try testing.expectEqualStrings("src/ü.zig", ledger.awards[0].label.slice());
    try testing.expectEqualStrings("make \"test\"\n", ledger.awards[1].label.slice());
    try testing.expectEqual(@as(i64, 11), ledger.awards[1].at_ms);
    try testing.expect(ledger.contains(testKey(1)) and ledger.contains(testKey(2)));
    try testing.expectEqualSlices(u8, &testKey(1), &ledger.keyAt(0));
    try testing.expectEqual(@as(u8, 0xab), ledger.findPaused("session-1", 7).?[0]);

    // A second save of the same delta is deduplicated by fact key.
    var again = try save(testing.allocator, home.home, "/w/repo", &pending, &merged, lock_deadline_ms);
    defer again.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 52), merged.xp);
    try testing.expectEqual(@as(u64, 1), merged.counters.tests_fixed);
}

test "independent writer deltas merge without double counting" {
    var home = try TestHome.init();
    defer home.deinit();
    var a: Ledger = .{};
    var b: Ledger = .{};
    _ = a.apply(.test_fixed, testKey(1), "make test", 1);
    _ = a.apply(.turn_completed, testKey(2), "", 2);
    _ = b.apply(.test_fixed, testKey(1), "make test", 3);
    _ = b.apply(.approval_granted, testKey(3), "shell", 4);
    var merged: Ledger = undefined;
    var first = try save(testing.allocator, home.home, "/w/repo", &a, &merged, lock_deadline_ms);
    defer first.deinit(testing.allocator);
    var second = try save(testing.allocator, home.home, "/w/repo", &b, &merged, lock_deadline_ms);
    defer second.deinit(testing.allocator);
    var loaded = try load(testing.allocator, home.home, "/w/repo");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 50 + 10 + 5), loaded.ledger.xp);
    try testing.expectEqual(@as(u64, 1), loaded.ledger.counters.tests_fixed);
    try testing.expectEqual(@as(u64, 1), loaded.ledger.counters.approvals_granted);
    try testing.expectEqual(@as(u16, 3), loaded.ledger.key_count);
}

fn expectMovedAside(home: *TestHome, root: []const u8, load_root: []const u8) !void {
    var result = try load(testing.allocator, home.home, load_root);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), result.ledger.xp);
    const path = result.recovered_from orelse return error.TestExpectedRecovery;
    const name = fileName(root);
    try testing.expect(std.mem.find(u8, path, ".reirin/crew/") != null);
    try testing.expect(std.mem.find(u8, path, ".corrupt-") != null);
    try testing.expectEqual(@as(usize, 1), try home.countEntries(&name));
    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    try testing.expectError(error.FileNotFound, crew.statFile(io_mod.getIo(), &name, .{}));
    _ = try std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{});
}

test "invalid ledger documents are quarantined instead of reused" {
    const cases = [_][]const u8{
        "{not json",
        "{\"schema_version\":2,\"workspace_root\":\"/w/repo\",\"xp\":0,\"counters\":{},\"streak\":0,\"achievements\":[],\"recent_awards\":[],\"missions\":[],\"fact_keys\":[]}",
        "{\"schema_version\":1,\"workspace_root\":\"/w/repo\",\"xp\":0,\"counters\":{},\"streak\":0,\"achievements\":[{\"id\":\"nope\",\"unlocked_at_ms\":1}],\"recent_awards\":[],\"missions\":[],\"fact_keys\":[]}",
        "{\"schema_version\":1,\"workspace_root\":\"/w/other\",\"xp\":5,\"counters\":{},\"streak\":0,\"achievements\":[],\"recent_awards\":[],\"missions\":[],\"fact_keys\":[]}",
    };
    for (cases) |bytes| {
        var home = try TestHome.init();
        defer home.deinit();
        try home.writeRaw("/w/repo", bytes, 0o600);
        try expectMovedAside(&home, "/w/repo", "/w/repo");
    }
}

test "oversize file is moved aside" {
    var home = try TestHome.init();
    defer home.deinit();
    const big = try testing.allocator.alloc(u8, max_file_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try home.writeRaw("/w/repo", big, 0o600);
    try expectMovedAside(&home, "/w/repo", "/w/repo");
}

test "world-readable file is moved aside" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "private file modes require POSIX permissions");
    var home = try TestHome.init();
    defer home.deinit();
    var pending: Ledger = .{};
    _ = pending.apply(.turn_completed, testKey(1), "", 1);
    var merged: Ledger = undefined;
    var saved = try save(testing.allocator, home.home, "/w/repo", &pending, &merged, lock_deadline_ms);
    defer saved.deinit(testing.allocator);
    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    try crew.setFilePermissions(io_mod.getIo(), &fileName("/w/repo"), .fromMode(0o644), .{});
    try expectMovedAside(&home, "/w/repo", "/w/repo");
}

test "save moves a corrupt file aside and starts fresh" {
    var home = try TestHome.init();
    defer home.deinit();
    try home.writeRaw("/w/repo", "[]", 0o600);
    var pending: Ledger = .{};
    _ = pending.apply(.turn_completed, testKey(1), "", 1);
    var merged: Ledger = undefined;
    var saved = try save(testing.allocator, home.home, "/w/repo", &pending, &merged, lock_deadline_ms);
    defer saved.deinit(testing.allocator);
    try testing.expect(saved.recovered_from != null);
    try testing.expectEqual(@as(u64, 10), merged.xp);
    var loaded = try load(testing.allocator, home.home, "/w/repo");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 10), loaded.ledger.xp);
}

test "busy lock leaves the ledger file untouched" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "advisory lock contention requires POSIX locks");
    var home = try TestHome.init();
    defer home.deinit();
    var dir = try openCrewDirForWrite(home.home);
    defer dir.close();
    var held = try io_mod.acquireTimedAdvisoryLock(&dir, &lockName("/w/repo"), 0);
    defer held.release();
    var pending: Ledger = .{};
    _ = pending.apply(.turn_completed, testKey(1), "", 1);
    var merged: Ledger = undefined;
    try testing.expectError(error.LockBusy, save(testing.allocator, home.home, "/w/repo", &pending, &merged, 0));
    try testing.expectError(error.FileNotFound, dir.dir.statFile(io_mod.getIo(), &fileName("/w/repo"), .{}));
}

test "ledger recovery quarantines linked records without modifying their targets" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "linked record checks require POSIX links");
    for ([_]bool{ false, true }) |hard_link| {
        var home = try TestHome.init();
        defer home.deinit();
        var crew = try openCrewDirForWrite(home.home);
        defer crew.close();
        try crew.dir.writeFile(io_mod.getIo(), .{ .sub_path = "target", .data = "untouched", .flags = .{ .permissions = io_mod.private_file_permissions } });
        const name = fileName("/w/repo");
        if (hard_link) {
            try crew.dir.hardLink("target", crew.dir, &name, io_mod.getIo(), .{});
        } else {
            try crew.dir.symLink(io_mod.getIo(), "target", &name, .{});
        }
        try expectMovedAside(&home, "/w/repo", "/w/repo");
        var target = try crew.dir.openFile(io_mod.getIo(), "target", .{});
        defer target.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(testing.allocator, &target, 64);
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings("untouched", bytes);
    }
}
