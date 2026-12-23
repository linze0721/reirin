const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const test_tier = @import("test_tier");

/// Zig 0.16's Windows `Permissions.readOnly` references a constant missing
/// from `std.os.windows`, so read the attribute bit directly there.
fn readOnly(permissions: std.Io.File.Permissions) bool {
    if (comptime builtin.os.tag == .windows) return permissions.toAttributes().READONLY;
    return permissions.readOnly();
}

const bundle = "reirin-computer.app";
const recovery_marker = ".reirin-update-recovery";

const Entry = struct {
    name: []const u8,
    backup: []const u8,
    kind: std.Io.File.Kind = .file,
    existed: bool = false,
    backed_up: bool = false,
    published: bool = false,
};

/// Publish a fully validated extraction from a private stage on the install
/// filesystem. Every destination is checked before the first modification.
/// Each executable is replaced by rename, never by truncating a running file.
/// On failure all originals are restored. If restoration itself fails, returns
/// RollbackFailed: the caller MUST preserve the stage's .previous-* backups.
/// Windows retains name.exe.old beside the installed binaries until next-start
/// cleanup. A durable recovery marker protects those originals until publication
/// or rollback succeeds; an existing marker requires manual recovery first.
pub fn install(install_dir: std.Io.Dir, stage_dir: std.Io.Dir, target: []const u8) !void {
    const windows = std.mem.eql(u8, target, "x86_64-windows-gnu");
    const macos = std.mem.eql(u8, target, "aarch64-macos");
    if (!windows and !macos and !std.mem.eql(u8, target, "x86_64-linux-gnu") and !std.mem.eql(u8, target, "aarch64-linux-gnu")) return error.UnsupportedTarget;
    if (windows and try recoveryMarkerPresent(install_dir)) return error.RecoveryRequired;
    var entries = [_]Entry{
        .{ .name = if (windows) "reirin.exe" else "reirin", .backup = if (windows) "reirin.exe.old" else ".previous-reirin" },
        .{ .name = if (windows) "reirin-computer.exe" else "reirin-computer", .backup = if (windows) "reirin-computer.exe.old" else ".previous-reirin-computer" },
        .{ .name = bundle, .backup = ".previous-bundle", .kind = .directory },
    };
    const selected = entries[0..if (macos) @as(usize, 3) else 2];
    const backup_dir = if (windows) install_dir else stage_dir;
    const io = io_mod.getIo();
    if (readOnly((try install_dir.stat(io)).permissions)) return error.AccessDenied;
    for (selected) |*entry| {
        const staged = try stage_dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (staged.kind != entry.kind) return error.InvalidStagedMember;
        const existing: ?std.Io.File.Stat = install_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |stat| {
            if (stat.kind != entry.kind) return error.InvalidInstallDestination;
            if (readOnly(stat.permissions)) return error.AccessDenied;
            entry.existed = true;
        }
        if (backup_dir.statFile(io, entry.backup, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    if (macos) {
        // Do not admit a staged symlink masquerading as a validated app bundle.
        for ([_][]const u8{ bundle ++ "/Contents", bundle ++ "/Contents/MacOS" }) |path| {
            if ((try stage_dir.statFile(io, path, .{ .follow_symlinks = false })).kind != .directory) return error.InvalidStagedMember;
        }
        for ([_][]const u8{ bundle ++ "/Contents/MacOS/reirin-computer", bundle ++ "/Contents/Info.plist" }) |path| {
            if ((try stage_dir.statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidStagedMember;
        }
        if (selected[2].existed) {
            for ([_][]const u8{ bundle ++ "/Contents", bundle ++ "/Contents/MacOS", bundle ++ "/Contents/MacOS/reirin-computer", bundle ++ "/Contents/Info.plist" }, 0..) |path, index| {
                const stat = install_dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const expected_kind: std.Io.File.Kind = if (index < 2) .directory else .file;
                if (stat.kind != expected_kind) return error.InvalidInstallDestination;
                if (readOnly(stat.permissions)) return error.AccessDenied;
            }
        }
    }
    if (windows) try createRecoveryMarker(install_dir);
    publish(selected, install_dir, stage_dir, backup_dir, windows) catch |err| {
        rollback(selected, install_dir, stage_dir, backup_dir, windows) catch return error.RollbackFailed;
        if (windows) try clearRecoveryMarker(install_dir);
        return err;
    };
    if (windows) try clearRecoveryMarker(install_dir);
    // On Unix the caller's stage cleanup removes old hard links and the bundle
    // backup. Windows backups are intentionally outside the stage and retained.
}

fn publish(entries: []Entry, install_dir: std.Io.Dir, stage_dir: std.Io.Dir, backup_dir: std.Io.Dir, windows: bool) !void {
    const io = io_mod.getIo();
    for (entries) |*entry| {
        if (!entry.existed) continue;
        if (windows or entry.kind == .directory) {
            try io_mod.renameNative(install_dir, entry.name, backup_dir, entry.backup);
        } else {
            // A hard link preserves the old inode without a gap at its public
            // name. It also refuses cross-filesystem staging before publishing.
            try install_dir.hardLink(entry.name, backup_dir, entry.backup, io, .{});
        }
        entry.backed_up = true;
    }
    for (entries) |*entry| {
        try io_mod.renameNative(stage_dir, entry.name, install_dir, entry.name);
        entry.published = true;
    }
}

fn rollback(entries: []Entry, install_dir: std.Io.Dir, stage_dir: std.Io.Dir, backup_dir: std.Io.Dir, windows: bool) !void {
    var failed = false;
    var index = entries.len;
    while (index != 0) {
        index -= 1;
        const entry = &entries[index];
        const moved_original = windows or entry.kind == .directory;
        if (entry.published and (entry.kind == .directory or !entry.backed_up)) {
            // Nonempty directories cannot replace one another, and a newly
            // introduced destination must disappear when restoring absence.
            io_mod.renameNative(install_dir, entry.name, stage_dir, entry.name) catch {
                failed = true;
                continue;
            };
        }
        if (entry.backed_up and (entry.published or moved_original)) {
            io_mod.renameNative(backup_dir, entry.backup, install_dir, entry.name) catch {
                failed = true;
                continue;
            };
            entry.backed_up = false;
        }
    }
    if (failed) return error.RollbackFailed;
}

fn recoveryMarkerPresent(install_dir: std.Io.Dir) !bool {
    _ = install_dir.statFile(io_mod.getIo(), recovery_marker, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn createRecoveryMarker(install_dir: std.Io.Dir) !void {
    const io = io_mod.getIo();
    const marker = install_dir.createFile(io, recovery_marker, .{ .exclusive = true, .permissions = io_mod.private_file_permissions }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.RecoveryRequired,
        else => return err,
    };
    defer marker.close(io);
    // No original has moved yet. A failure while creating the guard can safely
    // remove it; once this returns, only a successful transaction may clear it.
    errdefer install_dir.deleteFile(io, recovery_marker) catch {};
    try marker.writeStreamingAll(io, "Windows update interrupted or in progress. Preserve *.exe.old and .reirin-update-* for recovery.\n");
    try io_mod.syncFile(marker);
    try io_mod.syncVerifiedDir(install_dir);
}

fn clearRecoveryMarker(install_dir: std.Io.Dir) !void {
    try install_dir.deleteFile(io_mod.getIo(), recovery_marker);
    try io_mod.syncVerifiedDir(install_dir);
}

/// Best effort cleanup of known Windows .old executable files. The caller admits
/// only native Windows startup. Recovery markers (of any file kind) and status
/// errors fail closed so interrupted transactions never lose their originals.
pub fn cleanupOld(install_dir: std.Io.Dir) void {
    if (recoveryMarkerPresent(install_dir) catch return) return;
    const io = io_mod.getIo();
    for ([_][]const u8{ "reirin.exe.old", "reirin-computer.exe.old" }) |name| {
        const stat = install_dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind == .file) install_dir.deleteFile(io, name) catch {};
    }
}

const TestRenameFailure = struct {
    base: std.Io,
    stage: std.Io.Dir,
    fail_name: []const u8,
    fail_restore: bool = false,
    failed_publish: bool = false,
    marker_observed: bool = false,
    var installed: ?*TestRenameFailure = null;

    fn rename(userdata: ?*anyopaque, from: std.Io.Dir, source: []const u8, to: std.Io.Dir, destination: []const u8) std.Io.Dir.RenameError!void {
        const self = installed.?;
        if (std.mem.endsWith(u8, destination, ".old")) self.marker_observed = recoveryMarkerPresent(to) catch false;
        if (!self.failed_publish and from.handle == self.stage.handle and std.mem.eql(u8, source, self.fail_name)) {
            self.failed_publish = true;
            return error.AccessDenied;
        }
        if (self.fail_restore and self.failed_publish and (std.mem.startsWith(u8, source, ".previous-") or std.mem.endsWith(u8, source, ".old"))) return error.AccessDenied;
        return self.base.vtable.dirRename(userdata, from, source, to, destination);
    }
};

fn testWrite(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(name)) |parent| try dir.createDirPath(io_mod.getIo(), parent);
    try dir.writeFile(io_mod.getIo(), .{ .sub_path = name, .data = bytes });
}

fn testRead(dir: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try dir.readFile(io_mod.getIo(), name, &buffer));
}

test "update replacement publishes both executables and retains Windows old images" {
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |windows| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const main = if (windows) "reirin.exe" else "reirin";
        const companion = if (windows) "reirin-computer.exe" else "reirin-computer";
        try testWrite(tmp.dir, main, "old main");
        try testWrite(tmp.dir, companion, "old companion");
        try testWrite(stage, main, "new main");
        try testWrite(stage, companion, "new companion");
        try install(tmp.dir, stage, if (windows) "x86_64-windows-gnu" else "x86_64-linux-gnu");
        try testRead(tmp.dir, main, "new main");
        try testRead(tmp.dir, companion, "new companion");
        if (windows) {
            try testRead(tmp.dir, "reirin.exe.old", "old main");
            try testRead(tmp.dir, "reirin-computer.exe.old", "old companion");
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), recovery_marker, .{}));
        } else {
            try testRead(stage, ".previous-reirin", "old main");
            try testRead(stage, ".previous-reirin-computer", "old companion");
        }
    }
}

test "update replacement rolls back first binary when companion publish fails" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "rename failure injection requires POSIX std.Io boundary");
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |windows| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        const main = if (windows) "reirin.exe" else "reirin";
        const companion = if (windows) "reirin-computer.exe" else "reirin-computer";
        try testWrite(tmp.dir, main, "old main");
        try testWrite(tmp.dir, companion, "old companion");
        try testWrite(stage, main, "new main");
        try testWrite(stage, companion, "new companion");
        const base = io_mod.getIo();
        var failure: TestRenameFailure = .{ .base = base, .stage = stage, .fail_name = companion };
        var vtable = base.vtable.*;
        vtable.dirRename = TestRenameFailure.rename;
        TestRenameFailure.installed = &failure;
        io_mod.setIo(.{ .userdata = base.userdata, .vtable = &vtable });
        defer {
            io_mod.setIo(base);
            TestRenameFailure.installed = null;
        }
        try std.testing.expectError(error.AccessDenied, install(tmp.dir, stage, if (windows) "x86_64-windows-gnu" else "x86_64-linux-gnu"));
        try std.testing.expect(failure.failed_publish);
        try testRead(tmp.dir, main, "old main");
        try testRead(tmp.dir, companion, "old companion");
        if (windows) {
            try std.testing.expect(failure.marker_observed);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), recovery_marker, .{}));
        }
    }
}

test "update replacement rolls back both binaries and mac bundle as one transaction" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "rename failure injection requires POSIX std.Io boundary");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    for ([_][]const u8{ "reirin", "reirin-computer", bundle ++ "/Contents/MacOS/reirin-computer", bundle ++ "/Contents/Info.plist" }) |name| {
        try testWrite(tmp.dir, name, "old member");
        try testWrite(stage, name, "new member");
    }
    const base = io_mod.getIo();
    var failure: TestRenameFailure = .{ .base = base, .stage = stage, .fail_name = bundle };
    var vtable = base.vtable.*;
    vtable.dirRename = TestRenameFailure.rename;
    TestRenameFailure.installed = &failure;
    io_mod.setIo(.{ .userdata = base.userdata, .vtable = &vtable });
    defer {
        io_mod.setIo(base);
        TestRenameFailure.installed = null;
    }
    try std.testing.expectError(error.AccessDenied, install(tmp.dir, stage, "aarch64-macos"));
    try std.testing.expect(failure.failed_publish);
    for ([_][]const u8{ "reirin", "reirin-computer", bundle ++ "/Contents/MacOS/reirin-computer", bundle ++ "/Contents/Info.plist" }) |name| try testRead(tmp.dir, name, "old member");
}

test "update replacement preserves recovery backups when rollback fails" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "rename failure injection requires POSIX std.Io boundary");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    for ([_][]const u8{ "reirin", "reirin-computer" }) |name| {
        try testWrite(tmp.dir, name, "old member");
        try testWrite(stage, name, "new member");
    }
    const base = io_mod.getIo();
    var failure: TestRenameFailure = .{ .base = base, .stage = stage, .fail_name = "reirin-computer", .fail_restore = true };
    var vtable = base.vtable.*;
    vtable.dirRename = TestRenameFailure.rename;
    TestRenameFailure.installed = &failure;
    io_mod.setIo(.{ .userdata = base.userdata, .vtable = &vtable });
    defer {
        io_mod.setIo(base);
        TestRenameFailure.installed = null;
    }
    try std.testing.expectError(error.RollbackFailed, install(tmp.dir, stage, "x86_64-linux-gnu"));
    try testRead(stage, ".previous-reirin", "old member");
    try testRead(stage, ".previous-reirin-computer", "old member");
    try testRead(tmp.dir, "reirin-computer", "old member");
}

test "update replacement preflights all destinations and refuses read-only files" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX read-only mode test");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    for ([_][]const u8{ "reirin", "reirin-computer" }) |name| {
        try testWrite(tmp.dir, name, "old member");
        try testWrite(stage, name, "new member");
    }
    const readonly = try tmp.dir.openFile(io_mod.getIo(), "reirin-computer", .{});
    defer readonly.close(io_mod.getIo());
    try readonly.setPermissions(io_mod.getIo(), .fromMode(0o444));
    defer readonly.setPermissions(io_mod.getIo(), .fromMode(0o644)) catch {};
    try std.testing.expectError(error.AccessDenied, install(tmp.dir, stage, "x86_64-linux-gnu"));
    try testRead(tmp.dir, "reirin", "old member");
    try testRead(tmp.dir, "reirin-computer", "old member");
    try testRead(stage, "reirin", "new member");
    try std.testing.expectError(error.FileNotFound, stage.statFile(io_mod.getIo(), ".previous-reirin", .{}));
}

test "update replacement rejects invalid companion destination before touching main binary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    try testWrite(tmp.dir, "reirin", "old main");
    try tmp.dir.createDirPath(io_mod.getIo(), "reirin-computer");
    try testWrite(stage, "reirin", "new main");
    try testWrite(stage, "reirin-computer", "new companion");
    try std.testing.expectError(error.InvalidInstallDestination, install(tmp.dir, stage, "x86_64-linux-gnu"));
    try testRead(tmp.dir, "reirin", "old main");
    try testRead(stage, "reirin", "new main");
    try std.testing.expectError(error.FileNotFound, stage.statFile(io_mod.getIo(), ".previous-reirin", .{}));
}

test "update replacement restores absence when a previously missing binary was published" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "rename failure injection requires POSIX std.Io boundary");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    try testWrite(stage, "reirin", "new main");
    try testWrite(stage, "reirin-computer", "new companion");
    const base = io_mod.getIo();
    var failure: TestRenameFailure = .{ .base = base, .stage = stage, .fail_name = "reirin-computer" };
    var vtable = base.vtable.*;
    vtable.dirRename = TestRenameFailure.rename;
    TestRenameFailure.installed = &failure;
    io_mod.setIo(.{ .userdata = base.userdata, .vtable = &vtable });
    defer {
        io_mod.setIo(base);
        TestRenameFailure.installed = null;
    }
    try std.testing.expectError(error.AccessDenied, install(tmp.dir, stage, "x86_64-linux-gnu"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "reirin", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "reirin-computer", .{}));
    try testRead(stage, "reirin", "new main");
}

test "update replacement publishes complete macOS computer bundle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    const names = [_][]const u8{ "reirin", "reirin-computer", bundle ++ "/Contents/MacOS/reirin-computer", bundle ++ "/Contents/Info.plist" };
    for (names) |name| {
        try testWrite(tmp.dir, name, "old member");
        try testWrite(stage, name, "new member");
    }
    try install(tmp.dir, stage, "aarch64-macos");
    for (names) |name| try testRead(tmp.dir, name, "new member");
    try testRead(stage, ".previous-bundle/Contents/MacOS/reirin-computer", "old member");
    try testRead(stage, ".previous-bundle/Contents/Info.plist", "old member");
}

test "update replacement next-start cleanup removes only known regular Windows old files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testWrite(tmp.dir, "reirin.exe.old", "previous image");
    try testWrite(tmp.dir, "unrelated.old", "keep");
    try tmp.dir.createDirPath(io_mod.getIo(), "reirin-computer.exe.old");
    cleanupOld(tmp.dir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "reirin.exe.old", .{}));
    try testRead(tmp.dir, "unrelated.old", "keep");
    try std.testing.expectEqual(std.Io.File.Kind.directory, (try tmp.dir.statFile(io_mod.getIo(), "reirin-computer.exe.old", .{})).kind);
}

test "update replacement preserves Windows originals and recovery marker after failed rollback" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "rename failure injection requires POSIX std.Io boundary");
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
    defer stage.close(io_mod.getIo());
    try testWrite(tmp.dir, "reirin.exe", "original main");
    try testWrite(tmp.dir, "reirin-computer.exe", "original companion");
    try testWrite(stage, "reirin.exe", "new main");
    try testWrite(stage, "reirin-computer.exe", "new companion");
    const base = io_mod.getIo();
    var failure: TestRenameFailure = .{ .base = base, .stage = stage, .fail_name = "reirin-computer.exe", .fail_restore = true };
    var vtable = base.vtable.*;
    vtable.dirRename = TestRenameFailure.rename;
    TestRenameFailure.installed = &failure;
    io_mod.setIo(.{ .userdata = base.userdata, .vtable = &vtable });
    defer {
        io_mod.setIo(base);
        TestRenameFailure.installed = null;
    }
    try std.testing.expectError(error.RollbackFailed, install(tmp.dir, stage, "x86_64-windows-gnu"));
    try std.testing.expect(failure.marker_observed);
    try std.testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(io_mod.getIo(), recovery_marker, .{})).kind);
    cleanupOld(tmp.dir);
    try testRead(tmp.dir, "reirin.exe.old", "original main");
    try testRead(tmp.dir, "reirin-computer.exe.old", "original companion");
    try testRead(tmp.dir, "reirin.exe", "new main");
    // The stage no longer has the published main executable. RecoveryRequired
    // must still take precedence over staging and stale-backup errors.
    try std.testing.expectError(error.RecoveryRequired, install(tmp.dir, stage, "x86_64-windows-gnu"));
    try testRead(tmp.dir, "reirin.exe.old", "original main");
    try testRead(tmp.dir, "reirin-computer.exe.old", "original companion");
}

test "update replacement refuses interrupted Windows transactions and cleanup preserves originals" {
    for ([_]bool{ false, true }) |marker_directory| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var stage = try tmp.dir.createDirPathOpen(io_mod.getIo(), "stage", .{});
        defer stage.close(io_mod.getIo());
        try testWrite(tmp.dir, "reirin.exe", "interrupted new main");
        try testWrite(tmp.dir, "reirin.exe.old", "original main");
        try testWrite(tmp.dir, "reirin-computer.exe.old", "original companion");
        try testWrite(stage, "reirin.exe", "staged main");
        try testWrite(stage, "reirin-computer.exe", "staged companion");
        if (marker_directory) {
            try tmp.dir.createDirPath(io_mod.getIo(), recovery_marker);
        } else {
            // An empty guard is possible if the process exited after create.
            try testWrite(tmp.dir, recovery_marker, "");
        }
        cleanupOld(tmp.dir);
        try std.testing.expectError(error.RecoveryRequired, install(tmp.dir, stage, "x86_64-windows-gnu"));
        try testRead(tmp.dir, "reirin.exe.old", "original main");
        try testRead(tmp.dir, "reirin-computer.exe.old", "original companion");
        try testRead(tmp.dir, "reirin.exe", "interrupted new main");
        try testRead(stage, "reirin.exe", "staged main");
        try testRead(stage, "reirin-computer.exe", "staged companion");
    }
}
