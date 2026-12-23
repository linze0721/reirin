//! Append-only terminal identities, independent of the crew XP ledger and source sessions.
//! Missing reads create nothing. Invalid, unsafe, oversized, or unreadable state is an
//! error, never an empty replacement. Writers merge under their own advisory lock.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const session_paths = @import("../session/session_store_paths.zig");
const session_layout = @import("../session/session_layout.zig");
const session = @import("../session/session.zig");
const memorial = @import("memorial.zig");

const Allocator = std.mem.Allocator;
pub const max_page_entries = 64;
pub const max_file_bytes = 8 * 1024 * 1024;
const schema_version = 1;
const lock_deadline_ms = 500;

const PublicationOptions = struct {
    lock_timeout_ms: u64 = lock_deadline_ms,
    max_bytes: usize = max_file_bytes,
};

/// The caller owns the entries, which contain no borrowed strings.
pub const Page = struct {
    entries: []memorial.Entry,
    revision: u64,
    total: usize,
    next_offset: ?usize,

    pub fn deinit(self: *Page, alloc: Allocator) void {
        alloc.free(self.entries);
        self.* = undefined;
    }
};

/// Stable insertion order; limits above 64 are clamped. An empty limit has no cursor.
pub fn page(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8, offset: usize, limit: usize) !Page {
    try validatePaths(home_dir, workspace_root);
    var dir = (try openCrewDir(home_dir, false)) orelse return emptyPage(alloc);
    defer dir.close();
    var document = try readDocument(alloc, dir.dir, &fileName(workspace_root), workspace_root);
    defer document.deinit(alloc);
    const start = @min(offset, document.entries.len);
    const count = @min(@min(limit, max_page_entries), document.entries.len - start);
    const entries = try alloc.alloc(memorial.Entry, count);
    errdefer alloc.free(entries);
    for (entries, document.entries[start..][0..count]) |*entry, value| entry.* = try memorial.Entry.parse(value);
    const end = start + count;
    return .{
        .entries = entries,
        .revision = document.revision,
        .total = document.entries.len,
        .next_offset = if (count != 0 and end < document.entries.len) end else null,
    };
}

/// Revisions are append-only record counts. Exact replay never changes the revision.
pub fn revision(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !u64 {
    try validatePaths(home_dir, workspace_root);
    var dir = (try openCrewDir(home_dir, false)) orelse return 0;
    defer dir.close();
    var document = try readDocument(alloc, dir.dir, &fileName(workspace_root), workspace_root);
    defer document.deinit(alloc);
    return document.revision;
}

/// Publishes immutable full (parent_id, child_id) records, or rejects the whole batch.
/// DurableReplacePostRenameFailed means publication may have occurred: exact replay
/// is safe. Nothing here reads, awards, filters, or changes crew XP or live agents.
pub fn publish(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8, entries: []const memorial.Entry) !void {
    return publishBatch(alloc, home_dir, workspace_root, entries, .{});
}

fn publishBatch(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    entries: []const memorial.Entry,
    options: PublicationOptions,
) !void {
    try validatePaths(home_dir, workspace_root);
    for (entries) |*entry| try validateEntry(entry);
    if (entries.len == 0) return;
    var dir = (try openCrewDir(home_dir, true)).?;
    defer dir.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&dir, &lockName(workspace_root), options.lock_timeout_ms);
    defer lock.release();
    var document = try readDocument(alloc, dir.dir, &fileName(workspace_root), workspace_root);
    defer document.deinit(alloc);

    // Allocate/serialize only when the batch actually adds a record. Each append is
    // budget-checked before examining another entry, bounding both index and output.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    var added: usize = 0;
    for (entries, 0..) |*entry, input_index| {
        const key: Identity = .{ .parent = entry.parent_id.slice(), .child = entry.child_id.slice() };
        const slot = try document.index.getOrPut(alloc, key);
        if (slot.found_existing) {
            const prior = switch (slot.value_ptr.*) {
                .disk => |index| try memorial.Entry.parse(document.entries[index]),
                .input => |index| entries[index],
            };
            if (!prior.eql(entry)) return error.CemeteryConflict;
            continue;
        }
        slot.value_ptr.* = .{ .input = input_index };
        if (added == 0) {
            try out.writer.writeAll("{\"schema_version\":1,\"workspace_root\":");
            try std.json.Stringify.value(session_paths.normalizeWorkspaceRoot(workspace_root), .{}, &out.writer);
            try out.writer.writeAll(",\"entries\":[");
            for (document.entries, 0..) |value, index| {
                if (index != 0) try out.writer.writeByte(',');
                try std.json.Stringify.value(value, .{}, &out.writer);
                try checkBudget(out.written().len, options.max_bytes);
            }
        }
        if (document.entries.len != 0 or added != 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(entry.*, .{}, &out.writer);
        try checkBudget(out.written().len, options.max_bytes);
        added += 1;
    }
    if (added == 0) return;
    try out.writer.writeAll("],\"revision\":");
    try std.json.Stringify.value(document.entries.len + added, .{}, &out.writer);
    try out.writer.writeAll("}\n");
    try checkBudget(out.written().len, options.max_bytes);
    try io_mod.durableReplaceVerified(alloc, &dir, &fileName(workspace_root), out.written());
}

/// Distinct from the XP file and lock, but uses exactly its workspace normalization.
pub fn fileName(workspace_root: []const u8) [78]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(session_paths.normalizeWorkspaceRoot(workspace_root), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower) ++ ".cemetery.json".*;
}

fn lockName(workspace_root: []const u8) [78]u8 {
    var name = fileName(workspace_root);
    @memcpy(name[73..], ".lock");
    return name;
}

fn checkBudget(size: usize, limit: usize) error{CemeteryTooLarge}!void {
    if (size > limit) return error.CemeteryTooLarge;
}

fn emptyPage(alloc: Allocator) !Page {
    return .{ .entries = try alloc.alloc(memorial.Entry, 0), .revision = 0, .total = 0, .next_offset = null };
}

fn validatePaths(home_dir: []const u8, workspace_root: []const u8) !void {
    try session_paths.validateWorkspaceRoot(home_dir);
    try session_paths.validateWorkspaceRoot(workspace_root);
}

fn validateEntry(entry: *const memorial.Entry) !void {
    if (entry.parent_id.len > entry.parent_id.buf.len or entry.child_id.len > entry.child_id.buf.len or
        entry.work_id.len > entry.work_id.buf.len or entry.name.len > entry.name.buf.len)
        return error.InvalidMemorial;
    session_layout.validateSessionId(entry.parent_id.slice()) catch return error.InvalidMemorial;
    session_layout.validateSessionId(entry.child_id.slice()) catch return error.InvalidMemorial;
    session.validateWorkId(entry.work_id.slice()) catch return error.InvalidMemorial;
    if (!std.unicode.utf8ValidateSlice(entry.name.slice())) return error.InvalidMemorial;
    if (entry.report) |*report| {
        if (report.cause.len > report.cause.buf.len or report.bio.len > report.bio.buf.len or
            report.last_words.len > report.last_words.buf.len) return error.InvalidMemorial;
        _ = try memorial.Report.init(report.cause.slice(), report.bio.slice(), report.last_words.slice());
    }
}

const Identity = struct { parent: []const u8, child: []const u8 };
const IdentityContext = struct {
    pub fn hash(_: IdentityContext, key: Identity) u64 {
        var state = std.hash.Wyhash.init(0);
        state.update(key.parent);
        // IDs cannot contain NUL, making the tuple boundary unambiguous.
        state.update(&.{0});
        state.update(key.child);
        return state.final();
    }

    pub fn eql(_: IdentityContext, a: Identity, b: Identity) bool {
        return std.mem.eql(u8, a.parent, b.parent) and std.mem.eql(u8, a.child, b.child);
    }
};
const Location = union(enum) { disk: usize, input: usize };
const IdentityMap = std.HashMapUnmanaged(Identity, Location, IdentityContext, std.hash_map.default_max_load_percentage);

const Document = struct {
    bytes: ?[]u8 = null,
    parsed: ?std.json.Parsed(std.json.Value) = null,
    entries: []const std.json.Value = &.{},
    revision: u64 = 0,
    index: IdentityMap = .empty,

    fn deinit(self: *Document, alloc: Allocator) void {
        self.index.deinit(alloc);
        if (self.parsed) |parsed| parsed.deinit();
        if (self.bytes) |bytes| alloc.free(bytes);
        self.* = undefined;
    }
};

fn readDocument(alloc: Allocator, dir: std.Io.Dir, name: []const u8, workspace_root: []const u8) !Document {
    const zio = io_mod.getIo();
    const path_stat = dir.statFile(zio, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    if (path_stat.kind != .file or path_stat.nlink != 1) return error.DurablePathUnsafe;
    var file = io_mod.openFileNoFollow(dir, name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    defer file.close(zio);
    const stat = try file.stat(zio);
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
    }
    if (stat.size > max_file_bytes) return error.CemeteryTooLarge;
    var document: Document = .{};
    errdefer document.deinit(alloc);
    // readFileToEnd treats reaching its limit as StreamTooLong. One lookahead byte
    // permits exactly max_file_bytes and still catches concurrent growth.
    document.bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return error.CemeteryTooLarge,
        else => return err,
    };
    try checkBudget(document.bytes.?.len, max_file_bytes);
    if (!std.unicode.utf8ValidateSlice(document.bytes.?)) return error.InvalidCemetery;
    document.parsed = std.json.parseFromSlice(std.json.Value, alloc, document.bytes.?, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = max_file_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidCemetery,
    };
    const value = document.parsed.?.value;
    if (value != .object or value.object.count() != 4) return error.InvalidCemetery;
    const version = value.object.get("schema_version") orelse return error.InvalidCemetery;
    const root = value.object.get("workspace_root") orelse return error.InvalidCemetery;
    const records = value.object.get("entries") orelse return error.InvalidCemetery;
    const stamp = value.object.get("revision") orelse return error.InvalidCemetery;
    if (version != .integer or version.integer != schema_version or root != .string or records != .array or
        stamp != .integer or stamp.integer < 0) return error.InvalidCemetery;
    if (!std.mem.eql(u8, root.string, session_paths.normalizeWorkspaceRoot(workspace_root))) return error.InvalidCemetery;
    document.entries = records.array.items;
    document.revision = @intCast(stamp.integer);
    if (document.revision != document.entries.len) return error.InvalidCemetery;
    for (document.entries, 0..) |record, index| {
        _ = memorial.Entry.parse(record) catch return error.InvalidCemetery;
        const key: Identity = .{
            .parent = record.object.get("parent_id").?.string,
            .child = record.object.get("child_id").?.string,
        };
        const slot = try document.index.getOrPut(alloc, key);
        if (slot.found_existing) return error.InvalidCemetery;
        slot.value_ptr.* = .{ .disk = index };
    }
    return document;
}

fn checkPrivateDir(dir: std.Io.Dir) !void {
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o700) return error.PrivateStatePermissionsUnsupported;
    }
}

fn openPrivateChild(parent: std.Io.Dir, name: []const u8, create: bool) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var child = parent.openDir(zio, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return null;
            // Only a directory created by this call may have its mode enforced by
            // the shared helper. A concurrent creator must pass the read checks.
            parent.createDir(zio, name, io_mod.private_dir_permissions) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => break :blk parent.openDir(zio, name, .{ .iterate = true, .follow_symlinks = false }) catch |open_err| switch (open_err) {
                    error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
                    else => return open_err,
                },
                else => return create_err,
            };
            var created = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, name);
            errdefer created.close();
            try io_mod.syncVerifiedDir(parent);
            return created;
        },
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer child.close(zio);
    // Never repair an existing unsafe directory as a side effect of publishing.
    try checkPrivateDir(child);
    return .{ .dir = child };
}

fn openCrewDir(home_dir: []const u8, create: bool) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home = io_mod.openDirAbsoluteNoFollow(home_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => if (create) return err else return null,
        error.SymLinkLoop, error.NotDir, error.InvalidPath => return error.DurablePathUnsafe,
        else => return err,
    };
    defer home.close(zio);
    var profile = (try openPrivateChild(home, profile_paths.root_dir_name, create)) orelse return null;
    defer profile.close();
    return openPrivateChild(profile.dir, "crew", create);
}

const testing = std.testing;
const test_root = "/workspace/cemetery";

const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,

    fn init() !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".") };
    }

    fn deinit(self: *TestHome) void {
        testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn crewDir(self: *TestHome) !std.Io.Dir {
        return self.tmp.dir.openDir(io_mod.getIo(), ".reirin/crew", .{ .iterate = true });
    }

    fn writeRaw(self: *TestHome, bytes: []const u8) !void {
        var dir = (try openCrewDir(self.home, true)).?;
        defer dir.close();
        const name = fileName(test_root);
        try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = &name, .data = bytes, .flags = .{ .permissions = io_mod.private_file_permissions } });
        if (comptime builtin.os.tag != .windows) try dir.dir.setFilePermissions(io_mod.getIo(), &name, .fromMode(0o600), .{});
    }

    fn readRaw(self: *TestHome) ![]u8 {
        var dir = try self.crewDir();
        defer dir.close(io_mod.getIo());
        var file = try dir.openFile(io_mod.getIo(), &fileName(test_root), .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(testing.allocator, &file, max_file_bytes + 2);
    }
};

fn testEntry(parent: []const u8, child: []const u8) memorial.Entry {
    return .{
        .parent_id = .init(parent),
        .child_id = .init(child),
        .name = .init("worker"),
        .root_turn_id = 77,
        .work_id = .init("reirinop:3:m:77:41:" ++ "0" ** 64),
        .work_generation = 1,
        .ended_at_ms = 1234,
        .outcome = .completed,
    };
}

fn fixture(alloc: Allocator, root: []const u8, entries: []const memorial.Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try std.json.Stringify.value(.{
        .schema_version = schema_version,
        .workspace_root = root,
        .revision = entries.len,
        .entries = entries,
    }, .{}, &out.writer);
    return out.toOwnedSlice();
}

test "cemetery absent reads and empty publication never create paths" {
    var home = try TestHome.init();
    defer home.deinit();
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), result.total);
    try testing.expectEqual(@as(usize, 0), result.entries.len);
    try testing.expect(result.next_offset == null);
    try testing.expectEqual(@as(u64, 0), try revision(testing.allocator, home.home, test_root));
    try publish(testing.allocator, home.home, test_root, &.{});
    try testing.expectError(error.FileNotFound, home.tmp.dir.statFile(io_mod.getIo(), ".reirin", .{}));
    const missing = try std.fs.path.join(testing.allocator, &.{ home.home, "missing" });
    defer testing.allocator.free(missing);
    var absent = try page(testing.allocator, missing, test_root, 0, 64);
    defer absent.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), try revision(testing.allocator, missing, test_root));
    try testing.expectError(error.FileNotFound, publish(testing.allocator, missing, test_root, &.{testEntry("parent", "child")}));
    try testing.expectError(error.InvalidDurableField, revision(testing.allocator, "", test_root));
    try testing.expectError(error.InvalidDurableField, revision(testing.allocator, home.home, "relative"));
}

test "cemetery preserves exact selftext optional reports and unknown historical time" {
    var home = try TestHome.init();
    defer home.deinit();
    var first = testEntry("parent", "child");
    first.report = try memorial.Report.init("任务完成", "修好持久化", "再会");
    var legacy = testEntry("parent", "legacy");
    legacy.outcome = .interrupted;
    legacy.ended_at_ms = null;
    legacy.root_turn_id = 0;
    legacy.work_generation = 0;
    try publish(testing.allocator, home.home, test_root ++ "/", &.{ first, legacy });
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), result.total);
    try testing.expectEqual(@as(u64, 2), result.revision);
    try testing.expect(first.eql(&result.entries[0]));
    try testing.expect(legacy.eql(&result.entries[1]));
    const before = try home.readRaw();
    defer testing.allocator.free(before);
    try publish(testing.allocator, home.home, test_root, &.{ legacy, first, first });
    const after = try home.readRaw();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(u64, 2), try revision(testing.allocator, home.home, test_root));
    if (comptime builtin.os.tag != .windows) {
        var dir = try home.crewDir();
        defer dir.close(io_mod.getIo());
        try testing.expectEqual(@as(std.posix.mode_t, 0o700), (try dir.stat(io_mod.getIo())).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), (try dir.statFile(io_mod.getIo(), &fileName(test_root), .{})).permissions.toMode() & 0o777);
    }
}

test "cemetery rejects every second terminal life atomically" {
    var home = try TestHome.init();
    defer home.deinit();
    var original = testEntry("parent", "child");
    original.report = try memorial.Report.init("done", "worked", "bye");
    try publish(testing.allocator, home.home, test_root, &.{original});
    const before = try home.readRaw();
    defer testing.allocator.free(before);
    for (0..8) |field| {
        var conflicting = original;
        switch (field) {
            0 => conflicting.name = .init("renamed"),
            1 => conflicting.root_turn_id += 1,
            2 => conflicting.work_id = .init("another-work"),
            3 => conflicting.work_generation += 1,
            4 => conflicting.ended_at_ms = null,
            5 => conflicting.outcome = .failed,
            6 => conflicting.report = null,
            7 => conflicting.report.?.last_words = .init("changed"),
            else => unreachable,
        }
        try testing.expectError(error.CemeteryConflict, publish(testing.allocator, home.home, test_root, &.{ testEntry("parent", "new-child"), conflicting }));
    }
    const after = try home.readRaw();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(u64, 1), try revision(testing.allocator, home.home, test_root));
}

test "cemetery keys full parent and child IDs and deduplicates the input batch" {
    var home = try TestHome.init();
    defer home.deinit();
    const a = testEntry("p" ** 255, "c" ** 254 ++ "a");
    const b = testEntry("p" ** 255, "c" ** 254 ++ "b");
    const c = testEntry("p" ** 254 ++ "x", "c" ** 254 ++ "a");
    try publish(testing.allocator, home.home, test_root, &.{ a, b, a, c, b });
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), result.total);
    try testing.expect(a.eql(&result.entries[0]));
    try testing.expect(b.eql(&result.entries[1]));
    try testing.expect(c.eql(&result.entries[2]));

    var conflicting = testEntry("new-parent", "new-child");
    const same = conflicting;
    conflicting.outcome = .cancelled;
    try testing.expectError(error.CemeteryConflict, publish(testing.allocator, home.home, test_root, &.{ same, conflicting }));
    try testing.expectEqual(@as(u64, 3), try revision(testing.allocator, home.home, test_root));
}

test "cemetery pages all records beyond 255 without eviction or narrow counters" {
    try test_tier.requireSlow();
    var home = try TestHome.init();
    defer home.deinit();
    const entries = try testing.allocator.alloc(memorial.Entry, 256);
    defer testing.allocator.free(entries);
    for (entries, 0..) |*entry, index| {
        var id_buf: [32]u8 = undefined;
        entry.* = testEntry("parent", try std.fmt.bufPrint(&id_buf, "child-{d}", .{index}));
    }
    try publish(testing.allocator, home.home, test_root, entries[0..200]);
    try publish(testing.allocator, home.home, test_root, entries[200..]);
    var offset: usize = 0;
    while (true) {
        var result = try page(testing.allocator, home.home, test_root, offset, 1000);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 256), result.total);
        try testing.expectEqual(@as(u64, 256), result.revision);
        try testing.expect(result.entries.len <= max_page_entries);
        for (result.entries, 0..) |*entry, index| try testing.expect(entry.eql(&entries[offset + index]));
        offset += result.entries.len;
        if (result.next_offset) |next| {
            try testing.expectEqual(offset, next);
        } else break;
    }
    try testing.expectEqual(@as(usize, 256), offset);
    var past = try page(testing.allocator, home.home, test_root, std.math.maxInt(usize), 64);
    defer past.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), past.entries.len);
    try testing.expect(past.next_offset == null);
    var zero = try page(testing.allocator, home.home, test_root, 0, 0);
    defer zero.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), zero.entries.len);
    try testing.expect(zero.next_offset == null);
}

test "cemetery survives deleting source sessions and never changes XP bytes" {
    var home = try TestHome.init();
    defer home.deinit();
    try home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/sessions/parent/subagent");
    if (comptime builtin.os.tag != .windows) try home.tmp.dir.setFilePermissions(io_mod.getIo(), ".reirin", .fromMode(0o700), .{});
    var crew = (try openCrewDir(home.home, true)).?;
    defer crew.close();
    const xp_name = @import("store.zig").fileName(test_root);
    const xp_bytes = "independent XP ledger bytes";
    try crew.dir.writeFile(io_mod.getIo(), .{ .sub_path = &xp_name, .data = xp_bytes });
    const entry = testEntry("parent", "child");
    try publish(testing.allocator, home.home, test_root, &.{entry});
    try home.tmp.dir.deleteTree(io_mod.getIo(), ".reirin/sessions");
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), result.total);
    try testing.expect(entry.eql(&result.entries[0]));
    var xp_file = try crew.dir.openFile(io_mod.getIo(), &xp_name, .{});
    defer xp_file.close(io_mod.getIo());
    const actual = try io_mod.readFileToEnd(testing.allocator, &xp_file, 1024);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(xp_bytes, actual);
}

test "cemetery malformed files are errors and are never moved reset or overwritten" {
    var home = try TestHome.init();
    defer home.deinit();
    const invalid = [_][]const u8{
        "{not-json",                                                                                                            "[]",                                                                                 "{\"schema_version\":1,\"workspace_root\":\"/workspace/cemetery\",\"entries\":[],\"revision\":1}",
        "{\"schema_version\":2,\"workspace_root\":\"/workspace/cemetery\",\"entries\":[],\"revision\":0}",                      "{\"schema_version\":1,\"workspace_root\":\"/other\",\"entries\":[],\"revision\":0}", "{\"schema_version\":1,\"workspace_root\":\"/workspace/cemetery\",\"entries\":[],\"revision\":0,\"extra\":true}",
        "{\"schema_version\":1,\"schema_version\":1,\"workspace_root\":\"/workspace/cemetery\",\"entries\":[],\"revision\":0}", "\xff",
    };
    for (invalid) |bytes| {
        try home.writeRaw(bytes);
        try testing.expectError(error.InvalidCemetery, page(testing.allocator, home.home, test_root, 0, 64));
        try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));
        try testing.expectError(error.InvalidCemetery, publish(testing.allocator, home.home, test_root, &.{testEntry("parent", "child")}));
        const actual = try home.readRaw();
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(bytes, actual);
    }
    const entry = testEntry("parent", "child");
    const duplicate = try fixture(testing.allocator, test_root, &.{ entry, entry });
    defer testing.allocator.free(duplicate);
    try home.writeRaw(duplicate);
    try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));
}

test "cemetery validates typed and persisted IDs UTF8 and reports without truncation" {
    var home = try TestHome.init();
    defer home.deinit();
    for (0..7) |field| {
        var entry = testEntry("parent", "child");
        switch (field) {
            0 => entry.parent_id = .init("../parent"),
            1 => entry.child_id = .init("child/escape"),
            2 => entry.work_id = .init("\xff"),
            3 => entry.name = .init("\xff"),
            4 => entry.child_id.len = 256,
            5 => entry.report = .{ .cause = .init("done"), .bio = .init("bio"), .last_words = .init("bye\nforged") },
            6 => entry.report = .{ .cause = .init(" "), .bio = .init("bio"), .last_words = .init("bye") },
            else => unreachable,
        }
        try testing.expectError(error.InvalidMemorial, publish(testing.allocator, home.home, test_root, &.{entry}));
        if (field != 4) {
            const bytes = try fixture(testing.allocator, test_root, &.{entry});
            defer testing.allocator.free(bytes);
            try home.writeRaw(bytes);
            try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));
        }
    }
}

test "cemetery rejects unsafe directory permissions without repairing them" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "private directory modes require POSIX permissions");
    var home = try TestHome.init();
    defer home.deinit();
    var crew = (try openCrewDir(home.home, true)).?;
    crew.close();
    for ([_][]const u8{ ".reirin", ".reirin/crew" }) |path| {
        try home.tmp.dir.setFilePermissions(io_mod.getIo(), path, .fromMode(0o755), .{});
        try testing.expectError(error.PrivateStatePermissionsUnsupported, revision(testing.allocator, home.home, test_root));
        try testing.expectError(error.PrivateStatePermissionsUnsupported, publish(testing.allocator, home.home, test_root, &.{testEntry("parent", "child")}));
        try testing.expectEqual(@as(std.posix.mode_t, 0o755), (try home.tmp.dir.statFile(io_mod.getIo(), path, .{})).permissions.toMode() & 0o777);
        try home.tmp.dir.setFilePermissions(io_mod.getIo(), path, .fromMode(0o700), .{});
    }
}

test "cemetery rejects unsafe file and lock permissions without replacing the file" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "private file modes require POSIX permissions");
    var home = try TestHome.init();
    defer home.deinit();
    const entry = testEntry("parent", "child");
    try publish(testing.allocator, home.home, test_root, &.{entry});
    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    try crew.setFilePermissions(io_mod.getIo(), &fileName(test_root), .fromMode(0o644), .{});
    try testing.expectError(error.PrivateStatePermissionsUnsupported, page(testing.allocator, home.home, test_root, 0, 64));
    try testing.expectError(error.PrivateStatePermissionsUnsupported, publish(testing.allocator, home.home, test_root, &.{entry}));
    try crew.setFilePermissions(io_mod.getIo(), &fileName(test_root), .fromMode(0o600), .{});
    try crew.setFilePermissions(io_mod.getIo(), &lockName(test_root), .fromMode(0o644), .{});
    try testing.expectError(error.PrivateStatePermissionsUnsupported, publish(testing.allocator, home.home, test_root, &.{entry}));
    try testing.expectEqual(@as(u64, 1), try revision(testing.allocator, home.home, test_root));
}

test "cemetery rejects symlinked storage directories files locks and home components" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "storage symlink checks require POSIX links");
    var home = try TestHome.init();
    defer home.deinit();
    try home.tmp.dir.createDir(io_mod.getIo(), "outside", .fromMode(0o700));
    try home.tmp.dir.symLink(io_mod.getIo(), "outside", ".reirin", .{ .is_directory = true });
    try testing.expectError(error.DurablePathUnsafe, revision(testing.allocator, home.home, test_root));
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{testEntry("p", "c")}));
    try home.tmp.dir.deleteFile(io_mod.getIo(), ".reirin");
    var crew = (try openCrewDir(home.home, true)).?;
    defer crew.close();
    try crew.dir.writeFile(io_mod.getIo(), .{ .sub_path = "target", .data = "untouched" });
    try crew.dir.symLink(io_mod.getIo(), "target", &fileName(test_root), .{});
    try testing.expectError(error.DurablePathUnsafe, revision(testing.allocator, home.home, test_root));
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{testEntry("p", "c")}));
    try crew.dir.deleteFile(io_mod.getIo(), &fileName(test_root));
    // The rejected publish already created its ordinary advisory lock.
    try crew.dir.deleteFile(io_mod.getIo(), &lockName(test_root));
    try crew.dir.symLink(io_mod.getIo(), "target", &lockName(test_root), .{});
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{testEntry("p", "c")}));
    try home.tmp.dir.symLink(io_mod.getIo(), "outside", "linked-home", .{ .is_directory = true });
    const linked = try std.fs.path.join(testing.allocator, &.{ home.home, "linked-home" });
    defer testing.allocator.free(linked);
    try testing.expectError(error.DurablePathUnsafe, revision(testing.allocator, linked, test_root));
}

test "cemetery enforces its byte budget without evicting or resetting records" {
    var home = try TestHome.init();
    defer home.deinit();
    const prefix = try fixture(testing.allocator, test_root, &.{testEntry("parent", "child")});
    defer testing.allocator.free(prefix);
    const bytes = try testing.allocator.alloc(u8, max_file_bytes + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, ' ');
    @memcpy(bytes[0..prefix.len], prefix);
    // The exact budget still reads; one byte more is refused and left in place.
    try home.writeRaw(bytes[0..max_file_bytes]);
    try testing.expectEqual(@as(u64, 1), try revision(testing.allocator, home.home, test_root));
    try home.writeRaw(bytes);
    try testing.expectError(error.CemeteryTooLarge, revision(testing.allocator, home.home, test_root));
    try testing.expectError(error.CemeteryTooLarge, publish(testing.allocator, home.home, test_root, &.{testEntry("p", "c")}));
    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    try testing.expectEqual(@as(u64, max_file_bytes + 1), (try crew.statFile(io_mod.getIo(), &fileName(test_root), .{})).size);
}

test "cemetery oversized publication leaves the previous durable file intact" {
    var home = try TestHome.init();
    defer home.deinit();
    const original = testEntry("parent", "original");
    try publish(testing.allocator, home.home, test_root, &.{original});
    const before = try home.readRaw();
    defer testing.allocator.free(before);
    const next = testEntry("parent", "next");
    const expected = try fixture(testing.allocator, test_root, &.{ original, next });
    defer testing.allocator.free(expected);
    // Publication adds one newline; field ordering does not change byte length.
    const exact_bytes = expected.len + 1;
    try testing.expectError(error.CemeteryTooLarge, publishBatch(testing.allocator, home.home, test_root, &.{next}, .{ .max_bytes = exact_bytes - 1 }));
    const after = try home.readRaw();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try publishBatch(testing.allocator, home.home, test_root, &.{next}, .{ .max_bytes = exact_bytes });
    const published = try home.readRaw();
    defer testing.allocator.free(published);
    try testing.expectEqual(exact_bytes, published.len);
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), result.total);
    try testing.expect(original.eql(&result.entries[0]));
    try testing.expect(next.eql(&result.entries[1]));
}

test "cemetery lock contention and allocation errors leave durable state intact" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "advisory lock contention requires POSIX locks");
    var home = try TestHome.init();
    defer home.deinit();
    const entry = testEntry("parent", "child");
    try publish(testing.allocator, home.home, test_root, &.{entry});
    var dir = (try openCrewDir(home.home, true)).?;
    defer dir.close();
    {
        var held = try io_mod.acquireTimedAdvisoryLock(&dir, &lockName(test_root), 0);
        defer held.release();
        try testing.expectError(error.LockBusy, publishBatch(testing.allocator, home.home, test_root, &.{testEntry("parent", "other")}, .{ .lock_timeout_ms = 0 }));
    }
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, publish(failing.allocator(), home.home, test_root, &.{testEntry("parent", "other")}));
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), result.total);
    try testing.expect(entry.eql(&result.entries[0]));
}

test "cemetery rejects hardlinked records and nonregular targets" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "hardlink checks require POSIX links");
    var home = try TestHome.init();
    defer home.deinit();
    const entry = testEntry("parent", "child");
    try publish(testing.allocator, home.home, test_root, &.{entry});
    var crew = try home.crewDir();
    defer crew.close(io_mod.getIo());
    try crew.hardLink(&fileName(test_root), crew, "alias", io_mod.getIo(), .{});
    try testing.expectError(error.DurablePathUnsafe, revision(testing.allocator, home.home, test_root));
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{entry}));
    try crew.deleteFile(io_mod.getIo(), "alias");
    try testing.expectEqual(@as(u64, 1), try revision(testing.allocator, home.home, test_root));
    try crew.deleteFile(io_mod.getIo(), &fileName(test_root));
    try crew.createDir(io_mod.getIo(), &fileName(test_root), .fromMode(0o700));
    try testing.expectError(error.DurablePathUnsafe, page(testing.allocator, home.home, test_root, 0, 64));
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{entry}));
}

test "cemetery rejects a symlinked crew directory without touching its target" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "directory symlink checks require POSIX links");
    var home = try TestHome.init();
    defer home.deinit();
    try home.tmp.dir.createDir(io_mod.getIo(), ".reirin", .fromMode(0o700));
    try home.tmp.dir.createDir(io_mod.getIo(), "outside", .fromMode(0o700));
    try home.tmp.dir.symLink(io_mod.getIo(), "../outside", ".reirin/crew", .{ .is_directory = true });
    try testing.expectError(error.DurablePathUnsafe, revision(testing.allocator, home.home, test_root));
    try testing.expectError(error.DurablePathUnsafe, publish(testing.allocator, home.home, test_root, &.{testEntry("p", "c")}));
    const outside_name = "outside/" ++ fileName(test_root);
    try testing.expectError(error.FileNotFound, home.tmp.dir.statFile(io_mod.getIo(), outside_name, .{}));
}

test "cemetery rejects overlong persisted IDs and unknown terminal fields" {
    var home = try TestHome.init();
    defer home.deinit();
    const valid = try fixture(testing.allocator, test_root, &.{testEntry("parent", "child")});
    defer testing.allocator.free(valid);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, valid, .{});
    defer parsed.deinit();
    const record = &parsed.value.object.getPtr("entries").?.array.items[0];
    record.object.getPtr("child_id").?.* = .{ .string = "c" ** 256 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer mem_utils.deinitWriter(&out);
    try std.json.Stringify.value(parsed.value, .{}, &out.writer);
    try home.writeRaw(out.written());
    try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));

    record.object.getPtr("child_id").?.* = .{ .string = "child" };
    try record.object.put(parsed.arena.allocator(), "active", .{ .bool = true });
    var extra: std.Io.Writer.Allocating = .init(testing.allocator);
    defer mem_utils.deinitWriter(&extra);
    try std.json.Stringify.value(parsed.value, .{}, &extra.writer);
    try home.writeRaw(extra.written());
    try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));
}

test "cemetery accepts real operation IDs, opaque session identities, and the full unsigned turn range" {
    var home = try TestHome.init();
    defer home.deinit();
    var operation = testEntry("_" ++ "p" ** 254, "-" ++ "c" ** 254);
    operation.name = .init("display/name: not authority");
    operation.report = try memorial.Report.init("finished: /task", "text, not a path", "bye: _/-");
    var maximum = testEntry("-parent", "_child");
    maximum.work_id = .init("界" ** 42 ++ "--");
    try testing.expectEqual(@as(usize, session.max_work_id_bytes), maximum.work_id.slice().len);
    var opaque_work = testEntry(".parent", "child..branch");
    opaque_work.work_id = .init("urn:work/path?identity=_opaque");
    var extreme = testEntry("parent", "extreme");
    extreme.root_turn_id = std.math.maxInt(u64);
    extreme.work_generation = std.math.maxInt(u64);
    try publish(testing.allocator, home.home, test_root, &.{ operation, maximum, opaque_work, extreme });
    var result = try page(testing.allocator, home.home, test_root, 0, 64);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), result.total);
    try testing.expect(operation.eql(&result.entries[0]));
    try testing.expect(maximum.eql(&result.entries[1]));
    try testing.expect(opaque_work.eql(&result.entries[2]));
    try testing.expect(extreme.eql(&result.entries[3]));
    try publish(testing.allocator, home.home, test_root, &.{ operation, maximum, opaque_work, extreme });
    try testing.expectEqual(@as(u64, 4), try revision(testing.allocator, home.home, test_root));
}

test "cemetery rejects invalid canonical work IDs at typed and persisted boundaries" {
    var home = try TestHome.init();
    defer home.deinit();
    const invalid = [_][]const u8{ "", "w" ** (session.max_work_id_bytes + 1), "work\x00tail", "\xff" };
    for (invalid) |work_id| {
        var entry = testEntry("_parent", "-child");
        entry.work_id = .init(work_id);
        try testing.expectError(error.InvalidMemorial, publish(testing.allocator, home.home, test_root, &.{entry}));
        const bytes = try fixture(testing.allocator, test_root, &.{entry});
        defer testing.allocator.free(bytes);
        try home.writeRaw(bytes);
        try testing.expectError(error.InvalidCemetery, revision(testing.allocator, home.home, test_root));
        try testing.expectError(error.InvalidCemetery, publish(testing.allocator, home.home, test_root, &.{testEntry("parent", "child")}));
        const actual = try home.readRaw();
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(bytes, actual);
    }
}
