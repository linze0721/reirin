//! Branch-only user-turn metadata kept beside main-shaped durable records.
//! Conversation frames and recovery checkpoints stay readable by older strict
//! decoders; admitted skills, presentation identity, and root attribution live
//! in these sidecars. Writers publish a sidecar before its main record, and
//! readers treat a missing, torn, or mismatched sidecar as absent metadata.
const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const types = @import("../shared/types.zig");
const skill_contract = @import("../skills/skill_contract.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const user_file = "user-meta.jsonl";
pub const recovery_file = "recovery-meta.json";
const max_user_file_bytes: usize = 32 * 1024 * 1024;
const max_recovery_file_bytes: usize = 1024 * 1024;

/// Metadata a strict main-shaped user record cannot carry. Borrowed.
pub const Fields = struct {
    skills: []const []const u8 = &.{},
    presentation_id: ?[]const u8 = null,
    root_turn_id: ?u64 = null,

    pub fn isEmpty(self: Fields) bool {
        return self.skills.len == 0 and self.presentation_id == null and self.root_turn_id == null;
    }

    fn valid(self: Fields) bool {
        for (self.skills) |name| if (skill_contract.invalidSkillNameCause(name) != null) return false;
        if (self.presentation_id) |id| if (types.ConversationIdentity.invalidReason(id) != null) return false;
        return self.root_turn_id != 0;
    }
};

/// A user record is identified by its envelope time and exact text. Both
/// survive tree projection, forks, and background copies unchanged.
pub const Key = struct {
    timestamp_ms: i64,
    digest: [16]u8,

    pub fn of(timestamp_ms: i64, text: []const u8) Key {
        return .{ .timestamp_ms = timestamp_ms, .digest = textDigest(text) };
    }
};

fn textDigest(text: []const u8) [16]u8 {
    var full: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &full, .{});
    return full[0..16].*;
}

const Line = struct {
    t: i64,
    h: []const u8,
    skills: []const []const u8 = &.{},
    presentation_id: ?[]const u8 = null,
    root_turn_id: ?u64 = null,
};

/// Owned lookup table for one session directory's user metadata.
pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.AutoHashMapUnmanaged(Key, Fields) = .empty,

    pub fn empty(alloc: Allocator) Index {
        return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    }

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Never fails resume on sidecar damage: unreadable lines are skipped and
    /// an unreadable file is an empty index. Only allocation failure escapes.
    pub fn load(alloc: Allocator, dir: *io_mod.VerifiedDir) Allocator.Error!Index {
        var index = Index.empty(alloc);
        errdefer index.deinit();
        const bytes = readOptional(alloc, dir, user_file, max_user_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                telemetry.log(.warn, "session", .{}, "user metadata sidecar ignored err={s}", .{@errorName(err)});
                return index;
            },
        } orelse return index;
        defer alloc.free(bytes);
        const a = index.arena.allocator();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const parsed = std.json.parseFromSliceLeaky(Line, a, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const fields: Fields = .{ .skills = parsed.skills, .presentation_id = parsed.presentation_id, .root_turn_id = parsed.root_turn_id };
            if (!fields.valid() or parsed.h.len != 32) continue;
            var digest: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&digest, parsed.h) catch continue;
            try index.entries.put(a, .{ .timestamp_ms = parsed.t, .digest = digest }, fields);
        }
        return index;
    }

    /// Borrowed from the index; null when the record has no sidecar entry.
    pub fn get(self: *const Index, timestamp_ms: i64, text: []const u8) ?Fields {
        if (self.entries.count() == 0) return null;
        return self.entries.get(Key.of(timestamp_ms, text));
    }
};

/// Fills fields absent from a decoded record. Inline fields written by
/// earlier branch builds remain authoritative for their own record.
pub fn merge(inline_fields: Fields, index: ?*const Index, timestamp_ms: i64, text: []const u8) Fields {
    if (!inline_fields.isEmpty()) return inline_fields;
    const table = index orelse return inline_fields;
    return table.get(timestamp_ms, text) orelse inline_fields;
}

pub const Pending = struct {
    timestamp_ms: i64,
    text: []const u8,
    fields: Fields,
};

/// Durably appends metadata before the caller publishes the matching records.
/// A record whose append later fails leaves an unmatched, harmless entry.
pub fn appendUsers(alloc: Allocator, dir: *io_mod.VerifiedDir, pending: []const Pending) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (pending) |entry| {
        if (entry.fields.isEmpty()) continue;
        if (!entry.fields.valid()) return error.InvalidSessionFormat;
        const digest = textDigest(entry.text);
        try std.json.Stringify.value(Line{
            .t = entry.timestamp_ms,
            .h = &std.fmt.bytesToHex(digest, .lower),
            .skills = entry.fields.skills,
            .presentation_id = entry.fields.presentation_id,
            .root_turn_id = entry.fields.root_turn_id,
        }, .{ .emit_null_optional_fields = false }, &out.writer);
        try out.writer.writeByte('\n');
    }
    if (out.written().len == 0) return;
    var created = false;
    var file = io_mod.openFileNoFollow(dir.dir, user_file, .{ .mode = .read_write, .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            created = true;
            break :blk try dir.dir.createFile(io_mod.getIo(), user_file, .{ .read = true, .truncate = false, .exclusive = true, .permissions = io_mod.private_file_permissions, .resolve_beneath = true });
        },
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.SessionPathUnsafe;
    var end = stat.size;
    // A crash can leave a torn final line; start ours on a fresh line.
    if (end > 0) {
        var last: [1]u8 = undefined;
        if (try file.readPositionalAll(io_mod.getIo(), &last, end - 1) == 1 and last[0] != '\n') {
            try file.writePositionalAll(io_mod.getIo(), "\n", end);
            end += 1;
        }
    }
    try file.writePositionalAll(io_mod.getIo(), out.written(), end);
    try io_mod.syncFile(file);
    if (created) try io_mod.syncVerifiedDir(dir.dir);
}

/// Copies a source session's user metadata into a new session directory.
pub fn copyUsers(alloc: Allocator, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir) !void {
    const bytes = readOptional(alloc, source, user_file, max_user_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.log(.warn, "session", .{}, "user metadata sidecar not copied err={s}", .{@errorName(err)});
            return;
        },
    } orelse return;
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, target, user_file, bytes);
}

/// Recovery checkpoint fields that main's strict recovery.json omits.
pub const Recovery = struct {
    user: Fields = .{},
    skill_ambiguities: []const []const u8 = &.{},
    skill_selection_captured: bool = false,

    pub fn isEmpty(self: Recovery) bool {
        return self.user.isEmpty() and self.skill_ambiguities.len == 0 and !self.skill_selection_captured;
    }
};

/// Owned copy of borrowed names; free each element and the slice.
pub fn dupeNames(alloc: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    if (names.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |name| alloc.free(name);
        alloc.free(out);
    }
    for (names, out) |name, *dest| {
        dest.* = try alloc.dupe(u8, name);
        copied += 1;
    }
    return out;
}

const RecoveryLine = struct {
    conversation_seq: u64,
    turn_id: u64,
    h: []const u8,
    skills: []const []const u8 = &.{},
    presentation_id: ?[]const u8 = null,
    root_turn_id: ?u64 = null,
    skill_ambiguities: []const []const u8 = &.{},
    skill_selection_captured: bool = false,
};

/// Publishes (or removes) the sidecar before the caller replaces recovery.json.
pub fn writeRecovery(alloc: Allocator, dir: *io_mod.VerifiedDir, conversation_seq: u64, turn_id: u64, text: []const u8, value: Recovery, ops: io_mod.DurableOps) !void {
    if (value.isEmpty()) return removeRecovery(dir);
    if (!value.user.valid()) return error.InvalidSessionFormat;
    for (value.skill_ambiguities) |name| if (skill_contract.invalidSkillNameCause(name) != null) return error.InvalidSessionFormat;
    const digest = textDigest(text);
    const bytes = try std.json.Stringify.valueAlloc(alloc, RecoveryLine{
        .conversation_seq = conversation_seq,
        .turn_id = turn_id,
        .h = &std.fmt.bytesToHex(digest, .lower),
        .skills = value.user.skills,
        .presentation_id = value.user.presentation_id,
        .root_turn_id = value.user.root_turn_id,
        .skill_ambiguities = value.skill_ambiguities,
        .skill_selection_captured = value.skill_selection_captured,
    }, .{ .emit_null_optional_fields = false });
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerifiedWithOps(alloc, dir, recovery_file, bytes, ops);
}

pub fn removeRecovery(dir: *io_mod.VerifiedDir) !void {
    dir.dir.deleteFile(io_mod.getIo(), recovery_file) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try io_mod.syncVerifiedDir(dir.dir);
}

/// Owned copy of the sidecar for exactly this checkpoint, else null.
pub fn loadRecovery(alloc: Allocator, dir: *io_mod.VerifiedDir, conversation_seq: u64, turn_id: u64, text: []const u8) Allocator.Error!?std.json.Parsed(RecoveryLine) {
    const bytes = readOptional(alloc, dir, recovery_file, max_recovery_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(RecoveryLine, alloc, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const value = parsed.value;
    const expected = std.fmt.bytesToHex(textDigest(text), .lower);
    const fields: Fields = .{ .skills = value.skills, .presentation_id = value.presentation_id, .root_turn_id = value.root_turn_id };
    var ambiguities_valid = true;
    for (value.skill_ambiguities) |name| if (skill_contract.invalidSkillNameCause(name) != null) {
        ambiguities_valid = false;
    };
    if (value.conversation_seq != conversation_seq or value.turn_id != turn_id or !std.mem.eql(u8, value.h, &expected) or !fields.valid() or !ambiguities_valid) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

fn readOptional(alloc: Allocator, dir: *io_mod.VerifiedDir, name: []const u8, max_bytes: usize) !?[]u8 {
    var file = io_mod.openExistingRegularFile(dir.dir, name, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &file, max_bytes);
}

test "user metadata sidecar round trips and ignores torn and invalid lines" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    try appendUsers(alloc, &dir, &.{
        .{ .timestamp_ms = 10, .text = "first", .fields = .{ .skills = &.{ "review", "zig" }, .presentation_id = "draft-1", .root_turn_id = 4 } },
        .{ .timestamp_ms = 11, .text = "plain", .fields = .{} },
    });
    // A torn tail from a crash must not swallow the next appended entry.
    {
        var file = try tmp.dir.openFile(std.testing.io, user_file, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        const size = (try file.stat(std.testing.io)).size;
        try file.writePositionalAll(std.testing.io, "{\"t\":12,\"h\":\"ab", size);
    }
    try appendUsers(alloc, &dir, &.{.{ .timestamp_ms = 13, .text = "second", .fields = .{ .root_turn_id = 7 } }});
    var index = try Index.load(alloc, &dir);
    defer index.deinit();
    const first = index.get(10, "first").?;
    try std.testing.expectEqualStrings("zig", first.skills[1]);
    try std.testing.expectEqualStrings("draft-1", first.presentation_id.?);
    try std.testing.expectEqual(@as(?u64, 4), first.root_turn_id);
    try std.testing.expectEqual(@as(?u64, 7), index.get(13, "second").?.root_turn_id);
    try std.testing.expect(index.get(10, "other text") == null);
    try std.testing.expect(index.get(11, "plain") == null);
    // Inline fields from earlier branch records win over the sidecar.
    const inline_fields = merge(.{ .root_turn_id = 9 }, &index, 10, "first");
    try std.testing.expectEqual(@as(?u64, 9), inline_fields.root_turn_id);
    try std.testing.expectEqual(@as(?u64, 4), merge(.{}, &index, 10, "first").root_turn_id);
    try std.testing.expectError(error.InvalidSessionFormat, appendUsers(alloc, &dir, &.{.{ .timestamp_ms = 1, .text = "x", .fields = .{ .skills = &.{"../bad"} } }}));
}

test "missing or garbage user metadata sidecar loads empty" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var absent = try Index.load(alloc, &dir);
    defer absent.deinit();
    try std.testing.expect(absent.get(1, "x") == null);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = user_file, .data = "not json\n{\"t\":1}\n\x00\xff\n" });
    var garbage = try Index.load(alloc, &dir);
    defer garbage.deinit();
    try std.testing.expectEqual(@as(u32, 0), garbage.entries.count());
}

test "recovery metadata sidecar binds to its exact checkpoint" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    try writeRecovery(alloc, &dir, 5, 3, "request", .{ .user = .{ .skills = &.{"review"}, .root_turn_id = 3 }, .skill_ambiguities = &.{"shared"}, .skill_selection_captured = true }, .{});
    {
        var loaded = (try loadRecovery(alloc, &dir, 5, 3, "request")).?;
        defer loaded.deinit();
        try std.testing.expectEqualStrings("review", loaded.value.skills[0]);
        try std.testing.expectEqualStrings("shared", loaded.value.skill_ambiguities[0]);
        try std.testing.expect(loaded.value.skill_selection_captured);
    }
    try std.testing.expect((try loadRecovery(alloc, &dir, 6, 3, "request")) == null);
    try std.testing.expect((try loadRecovery(alloc, &dir, 5, 4, "request")) == null);
    try std.testing.expect((try loadRecovery(alloc, &dir, 5, 3, "edited request")) == null);
    try writeRecovery(alloc, &dir, 5, 3, "request", .{}, .{});
    try std.testing.expect((try loadRecovery(alloc, &dir, 5, 3, "request")) == null);
}
