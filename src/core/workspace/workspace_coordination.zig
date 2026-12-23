//! App-owned workspace writer admission shared by checkpoints and ALL hosts.
//!
//! Writers acquire a shared lease BEFORE any turn/start hook/tool can write and
//! retain it through completion of end hooks and all spawned shell/subagent work.
//! A background job needs its own lease before its parent's lease is released.
//! Checkpoint capture/prepare/restore acquire an exclusive lease on the SAME file.
//! LockBusy is an admission refusal, never a debug-only skip for a writer.
//!
//! This closes the check/start race without enumerating sessions. Ordinary session
//! authority locks protect session histories, not workspace admission. A session
//! scan without common interception cannot establish workspace quiescence.
//! This module does not intercept execution by itself. The runtime owner must wire
//! every host (including unsaved/headless/ACP), hook and detached job before
//! enabling checkpoints. External editors and older binaries are not coordinated.
const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

pub const Lease = struct {
    lock: ?io_mod.TimedAdvisoryLock,

    pub fn release(self: *Lease) void {
        if (self.lock) |*lock| lock.release();
        self.lock = null;
    }
};

pub const Workspace = struct {
    directory: io_mod.VerifiedDir,
    /// Owned canonical path of the checkpoint storage directory.
    storage_root: []u8,
    /// Owned canonical workspace identity, also used to select the lock file.
    workspace_root: []u8,

    pub fn open(alloc: std.mem.Allocator, home_dir: []const u8, workspace_root: []const u8) !Workspace {
        const root_path = try io_mod.realpathAlloc(alloc, workspace_root);
        errdefer mem_utils.free(alloc, root_path);
        // HOME may follow symlinks; the private-state trust boundary starts at .reirin.
        const home = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home_dir, .{ .iterate = true });
        defer home.close(io_mod.getIo());
        var profile = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home, profile_paths.root_dir_name);
        defer profile.close();
        var checkpoints = try io_mod.openOrCreateVerifiedPrivateDir(&profile, "workspace-checkpoints");
        defer checkpoints.close();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(root_path, &digest, .{});
        const name = std.fmt.bytesToHex(digest, .lower);
        var directory = try io_mod.openOrCreateVerifiedPrivateDir(&checkpoints, &name);
        errdefer directory.close();
        return .{
            .directory = directory,
            .storage_root = try io_mod.dirRealpathAlloc(alloc, directory.dir, "."),
            .workspace_root = root_path,
        };
    }

    /// Leases own separate file handles and may outlive this directory handle.
    pub fn deinit(self: *Workspace, alloc: std.mem.Allocator) void {
        self.directory.close();
        mem_utils.free(alloc, self.storage_root);
        mem_utils.free(alloc, self.workspace_root);
        self.* = undefined;
    }

    pub fn acquire_writer(self: *Workspace) !Lease {
        var lease = Lease{ .lock = try io_mod.acquireTimedAdvisoryLockWithOps(&self.directory, "workspace.lock", 0, .{ .try_lock = try_shared }) };
        errdefer lease.release();
        // The check and writer lifetime are one critical section. An exclusive
        // restore cannot publish a journal between this check and execution.
        try self.require_no_pending_recovery();
        return lease;
    }

    /// Admission reads only small journal records and completion receipts. It
    /// never loads manifests/blobs or allocates in proportion to snapshot bytes.
    /// Caller holds either a shared writer lease or the exclusive checkpoint
    /// lease if the result will authorize work (a standalone check is advisory).
    pub fn require_no_pending_recovery(self: *Workspace) !void {
        var iter = self.directory.dir.iterate();
        var visited: usize = 0;
        while (try iter.next(io_mod.getIo())) |entry| {
            visited += 1;
            if (visited > 1_000_000) return error.CheckpointLimitExceeded;
            if (!std.mem.startsWith(u8, entry.name, "restore-") or !std.mem.endsWith(u8, entry.name, ".journal")) continue;
            var record: [256]u8 = undefined;
            const journal = try read_journal_record(self.directory.dir, entry.name, &record);
            if (try completed(self.directory.dir, entry.name)) continue;
            var name_buffer: [128]u8 = undefined;
            const resolved_name = try std.fmt.bufPrint(&name_buffer, "{s}.resolved", .{entry.name});
            var resolved_buffer: [256]u8 = undefined;
            const resolved = read_small(self.directory.dir, resolved_name, &resolved_buffer) catch |err| switch (err) {
                error.FileNotFound => return error.WorkspaceRecoveryRequired,
                else => return err,
            };
            const prefix = "REIRIN-WORKSPACE-RECOVERED-1\nby=";
            if (!std.mem.startsWith(u8, resolved, prefix) or resolved.len <= prefix.len or resolved[resolved.len - 1] != '\n') return error.CorruptJournal;
            const recovery_name = resolved[prefix.len .. resolved.len - 1];
            if (std.mem.eql(u8, recovery_name, entry.name)) return error.CorruptJournal;
            var recovery_buffer: [256]u8 = undefined;
            const recovery = try read_journal_record(self.directory.dir, recovery_name, &recovery_buffer);
            if (!std.mem.eql(u8, journal.backup, recovery.target) or !try completed(self.directory.dir, recovery_name)) return error.WorkspaceRecoveryRequired;
        }
    }

    /// No upgrade from a shared lease: finish/release this owner's writers first.
    /// Failure means capture is unavailable or restore must be refused.
    pub fn acquire_checkpoint(self: *Workspace) !Lease {
        return .{ .lock = try io_mod.acquireTimedAdvisoryLock(&self.directory, "workspace.lock", 0) };
    }
};

/// Native hosts use the same HOME-owned namespace, even without a saved session.
/// The returned lease owns its descriptor and needs no Workspace to stay alive.
pub fn acquire_writer(alloc: std.mem.Allocator, workspace_root: []const u8) !Lease {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var workspace = try Workspace.open(alloc, home, workspace_root);
    defer workspace.deinit(alloc);
    return workspace.acquire_writer();
}

fn read_small(dir: std.Io.Dir, name: []const u8, buffer: []u8) ![]const u8 {
    var file = try io_mod.openFileNoFollow(dir, name, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1 or stat.size > buffer.len) return error.CorruptJournal;
    const size: usize = @intCast(stat.size);
    if (try file.readPositionalAll(io_mod.getIo(), buffer[0..size], 0) != size) return error.CorruptJournal;
    return buffer[0..size];
}

fn read_journal_record(dir: std.Io.Dir, name: []const u8, buffer: []u8) !struct { target: []const u8, backup: []const u8 } {
    if (name.len != 48 or !std.mem.startsWith(u8, name, "restore-") or !std.mem.endsWith(u8, name, ".journal")) return error.CorruptJournal;
    for (name[8..40]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.CorruptJournal;
    const bytes = try read_small(dir, name, buffer);
    const prefix = "REIRIN-WORKSPACE-RESTORE-1\ntarget=";
    const middle = "\nbackup=";
    if (bytes.len != prefix.len + 64 + middle.len + 64 + 1 or !std.mem.startsWith(u8, bytes, prefix) or bytes[bytes.len - 1] != '\n') return error.CorruptJournal;
    if (!std.mem.eql(u8, bytes[prefix.len + 64 ..][0..middle.len], middle)) return error.CorruptJournal;
    const target = bytes[prefix.len..][0..64];
    const backup = bytes[prefix.len + 64 + middle.len ..][0..64];
    for (target) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.CorruptJournal;
    for (backup) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.CorruptJournal;
    return .{ .target = target, .backup = backup };
}

fn completed(dir: std.Io.Dir, name: []const u8) !bool {
    var name_buffer: [128]u8 = undefined;
    const marker = try std.fmt.bufPrint(&name_buffer, "{s}.complete", .{name});
    var buffer: [64]u8 = undefined;
    const bytes = read_small(dir, marker, &buffer) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (!std.mem.eql(u8, bytes, "complete\n")) return error.CorruptJournal;
    return true;
}

fn try_shared(_: ?*anyopaque, file: std.Io.File) anyerror!bool {
    return file.tryLock(io_mod.getIo(), .shared);
}

const posix_probe = struct {
    extern "c" fn fork() c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
    extern "c" fn _exit(status: c_int) noreturn;

    // Only async-signal-safe libc calls in the forked child: std.Io may own
    // worker threads in the parent. The second open description is independent
    // of the lease; an inherited duplicate of the lease would not test conflict.
    fn expect_blocked(workspace: *Workspace, operation: c_int) !void {
        const file = try workspace.directory.dir.openFile(std.testing.io, "workspace.lock", .{ .mode = .read_write });
        defer file.close(std.testing.io);
        const pid = fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            const result = flock(file.handle, operation | 4); // LOCK_NB
            _exit(if (result == -1 and std.c.errno(result) == .AGAIN) 0 else 1);
        }
        var status: c_int = 0;
        while (waitpid(pid, &status, 0) == -1) {
            if (std.c.errno(-1) != .INTR) return error.WaitFailed;
        }
        try std.testing.expectEqual(@as(c_int, 0), status);
    }
};

test "workspace coordination independent sessions exclude checkpoints until every writer ends" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "home", io_mod.private_dir_permissions);
    try tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    const root = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    defer a.free(root);
    var session_a = try Workspace.open(a, home, root);
    defer session_a.deinit(a);
    var session_b = try Workspace.open(a, home, root);
    defer session_b.deinit(a);
    var turn = try session_a.acquire_writer();
    defer turn.release();
    var shell = try session_b.acquire_writer();
    defer shell.release();
    try posix_probe.expect_blocked(&session_a, 2); // LOCK_EX in another process
    try std.testing.expectError(error.LockBusy, session_a.acquire_checkpoint());
    try std.testing.expectError(error.LockBusy, session_b.acquire_checkpoint());
    turn.release();
    try std.testing.expectError(error.LockBusy, session_a.acquire_checkpoint());
    shell.release();
    var capture = try session_a.acquire_checkpoint();
    defer capture.release();
    try posix_probe.expect_blocked(&session_b, 1); // LOCK_SH in another process
    try std.testing.expectError(error.LockBusy, session_b.acquire_writer());
    try std.testing.expectError(error.LockBusy, session_a.acquire_writer());
    try std.testing.expectError(error.LockBusy, session_b.acquire_checkpoint());
    capture.release();
    var next_turn = try session_b.acquire_writer();
    defer next_turn.release();
}

test "workspace coordination canonical aliases share admission but distinct workspaces do not" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "home", io_mod.private_dir_permissions);
    try tmp.dir.createDir(std.testing.io, "one", io_mod.private_dir_permissions);
    try tmp.dir.createDir(std.testing.io, "two", io_mod.private_dir_permissions);
    try tmp.dir.symLink(std.testing.io, "one", "alias", .{ .is_directory = true });
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    const parent = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    defer a.free(parent);
    const one = try std.fs.path.join(a, &.{ parent, "one" });
    defer a.free(one);
    const two = try std.fs.path.join(a, &.{ parent, "two" });
    defer a.free(two);
    const alias = try std.fs.path.join(a, &.{ parent, "alias" });
    defer a.free(alias);
    var first = try Workspace.open(a, home, one);
    defer first.deinit(a);
    var same = try Workspace.open(a, home, alias);
    defer same.deinit(a);
    var other = try Workspace.open(a, home, two);
    defer other.deinit(a);
    var checkpoint = try first.acquire_checkpoint();
    defer checkpoint.release();
    try std.testing.expectEqualStrings(first.storage_root, same.storage_root);
    try std.testing.expectError(error.LockBusy, same.acquire_writer());
    var independent = try other.acquire_writer();
    defer independent.release();
}

test "workspace coordination symlink HOME shares canonical storage and writer checkpoint admission" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "home", io_mod.private_dir_permissions);
    try tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
    try tmp.dir.symLink(std.testing.io, "home", "home-link", .{ .is_directory = true });
    const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    const parent = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
    defer a.free(parent);
    const home_link = try std.fs.path.join(a, &.{ parent, "home-link" });
    defer a.free(home_link);
    const root = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
    defer a.free(root);
    var linked = try Workspace.open(a, home_link, root);
    defer linked.deinit(a);
    var canonical = try Workspace.open(a, home, root);
    defer canonical.deinit(a);
    try std.testing.expectEqualStrings(canonical.storage_root, linked.storage_root);
    try std.testing.expectEqualStrings(canonical.workspace_root, linked.workspace_root);

    var linked_writer = try linked.acquire_writer();
    defer linked_writer.release();
    try std.testing.expectError(error.LockBusy, canonical.acquire_checkpoint());
    linked_writer.release();
    var canonical_writer = try canonical.acquire_writer();
    defer canonical_writer.release();
    try std.testing.expectError(error.LockBusy, linked.acquire_checkpoint());
    canonical_writer.release();

    var linked_checkpoint = try linked.acquire_checkpoint();
    defer linked_checkpoint.release();
    try std.testing.expectError(error.LockBusy, canonical.acquire_writer());
    try std.testing.expectError(error.LockBusy, canonical.acquire_checkpoint());
    linked_checkpoint.release();
    var canonical_checkpoint = try canonical.acquire_checkpoint();
    defer canonical_checkpoint.release();
    try std.testing.expectError(error.LockBusy, linked.acquire_writer());
    try std.testing.expectError(error.LockBusy, linked.acquire_checkpoint());
}

test "workspace coordination rejects private directory symlinks without mutating their targets" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |link_checkpoints| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "home", io_mod.private_dir_permissions);
        try tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
        try tmp.dir.createDir(std.testing.io, "outside", io_mod.private_dir_permissions);
        try tmp.dir.symLink(std.testing.io, "home", "home-link", .{ .is_directory = true });
        if (link_checkpoints) {
            try tmp.dir.createDir(std.testing.io, "home/.reirin", io_mod.private_dir_permissions);
            try tmp.dir.symLink(std.testing.io, "../../outside", "home/.reirin/workspace-checkpoints", .{ .is_directory = true });
        } else {
            try tmp.dir.symLink(std.testing.io, "../outside", "home/.reirin", .{ .is_directory = true });
        }
        const home = try io_mod.dirRealpathAlloc(a, tmp.dir, "home");
        defer a.free(home);
        const parent = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
        defer a.free(parent);
        const home_link = try std.fs.path.join(a, &.{ parent, "home-link" });
        defer a.free(home_link);
        const root = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
        defer a.free(root);
        try std.testing.expectError(error.DurablePathUnsafe, Workspace.open(a, home_link, root));
        try std.testing.expectError(error.DurablePathUnsafe, Workspace.open(a, home, root));

        // Refusal must not create checkpoint state through the private symlink.
        var outside = try tmp.dir.openDir(std.testing.io, "outside", .{ .iterate = true });
        defer outside.close(std.testing.io);
        var entries = outside.iterate();
        try std.testing.expect((try entries.next(std.testing.io)) == null);
    }
}
