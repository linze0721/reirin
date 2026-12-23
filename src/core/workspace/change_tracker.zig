const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const test_env = @import("../shared/test_env.zig");

const Allocator = std.mem.Allocator;

pub const OperationKind = enum {
    write,
    edit,
};

const FileOperation = struct {
    kind: OperationKind,
    path: []u8,
    previous_content: ?[]u8,
    timestamp_ms: i64,
};

/// Non-empty results own the removed operation's path. The caller must deinit
/// the result, including when formatting or publishing the undo notice fails.
const UndoResult = union(enum) {
    restored: []const u8,
    deleted: []const u8,
    /// The operation was consumed but could not be reversed, either because its
    /// preimage was never captured or because restoring it failed. Undo must not
    /// guess, and must not report this as a restore.
    unavailable: []const u8,
    empty,

    pub fn deinit(self: UndoResult, alloc: Allocator) void {
        switch (self) {
            .restored, .deleted, .unavailable => |path| mem_utils.free(alloc, path),
            .empty => {},
        }
    }
};

/// Session-owned undo history, shared by pointer with every root. Once shared,
/// this value must not move or be copied. All operations use the same allocator;
/// concurrent callers must supply an allocator that supports concurrent use.
/// The mutex protects journal memory only, never workspace/file operations.
pub const ChangeTracker = struct {
    mutex: std.Io.Mutex = .init,
    // Access only under mutex; readers outside this type use owned snapshots.
    stack: std.ArrayList(FileOperation) = .empty,
    total_content_bytes: usize = 0,

    const max_stack_size: usize = 100;
    const max_total_bytes: usize = 16 * 1024 * 1024;

    pub const Snapshot = struct {
        operations: []FileOperation,

        pub fn deinit(self: *Snapshot, alloc: Allocator) void {
            for (self.operations) |operation| freeOperation(alloc, operation);
            alloc.free(self.operations);
            self.operations = &.{};
        }
    };

    /// The session owner must stop and join all journal borrowers first.
    pub fn deinit(self: *ChangeTracker, alloc: Allocator) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.stack.items) |op| freeOperation(alloc, op);
        self.stack.deinit(alloc);
        self.stack = .empty;
        self.total_content_bytes = 0;
    }

    pub fn clear(self: *ChangeTracker, alloc: Allocator) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.stack.items) |op| freeOperation(alloc, op);
        self.stack.clearRetainingCapacity();
        self.total_content_bytes = 0;
    }

    /// Transfers ownership of op on success only. Appending under the mutex is
    /// the commit-observation order; timestamps do not reorder undo history.
    pub fn pushOperation(self: *ChangeTracker, alloc: Allocator, op: FileOperation) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.stack.ensureUnusedCapacity(alloc, 1);
        const op_bytes = operationBytes(op);
        while (self.stack.items.len >= max_stack_size or
            (self.stack.items.len > 0 and self.total_content_bytes +| op_bytes > max_total_bytes))
        {
            const oldest = self.stack.orderedRemove(0);
            self.total_content_bytes -= operationBytes(oldest);
            freeOperation(alloc, oldest);
        }
        self.stack.appendAssumeCapacity(op);
        self.total_content_bytes += op_bytes;
    }

    pub fn operationCount(self: *ChangeTracker) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stack.items.len;
    }
    /// Caller owns the newest target path. Admission must exclude root writers
    /// until undoLast consumes that same operation.
    pub fn lastPath(self: *ChangeTracker, alloc: Allocator) !?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stack.items.len == 0) return null;
        return try alloc.dupe(u8, self.stack.items[self.stack.items.len - 1].path);
    }

    /// Returns an independent copy owned by the caller, safe across appends,
    /// eviction, undo, session reset and owner teardown. Not an attribution log.
    pub fn snapshot(self: *ChangeTracker, alloc: Allocator) !Snapshot {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const operations = try alloc.alloc(FileOperation, self.stack.items.len);
        errdefer alloc.free(operations);
        var copied: usize = 0;
        errdefer for (operations[0..copied]) |operation| freeOperation(alloc, operation);
        for (self.stack.items, operations) |operation, *copy| {
            const path = try alloc.dupe(u8, operation.path);
            errdefer alloc.free(path);
            copy.* = .{
                .kind = operation.kind,
                .path = path,
                .previous_content = if (operation.previous_content) |content| try alloc.dupe(u8, content) else null,
                .timestamp_ms = operation.timestamp_ms,
            };
            copied += 1;
        }
        return .{ .operations = operations };
    }

    pub fn undoLast(self: *ChangeTracker, alloc: Allocator) UndoResult {
        const op = blk: {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const popped = self.stack.pop() orelse return .empty;
            self.total_content_bytes -= operationBytes(popped);
            break :blk popped;
        };
        // The popped operation is exclusively ours. Roots can keep observing
        // commits while the restore performs I/O against the shared workspace.

        switch (op.kind) {
            .write, .edit => {
                if (op.previous_content) |content| {
                    defer mem_utils.free(alloc, content);
                    // Replacement is atomic: a failed restore leaves the current file
                    // untouched and is reported, never swallowed. There is no in-place
                    // fallback for a file whose directory denies writes, since a mid-write
                    // failure would leave it half replaced, the damage undo exists to avoid.
                    io_mod.writeFileAtomic(alloc, op.path, content) catch |err| {
                        traceUnavailable(op, "restore_content", err);
                        return .{ .unavailable = op.path };
                    };
                    return .{ .restored = op.path };
                }

                std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), op.path) catch |err| {
                    // An already-absent file has reached the requested state. Every
                    // other failure leaves the file's state uncertain and must not
                    // be reported as a successful deletion.
                    if (err != error.FileNotFound) {
                        traceUnavailable(op, "delete_created", err);
                        return .{ .unavailable = op.path };
                    }
                };
                return .{ .deleted = op.path };
            },
        }
    }

    fn operationBytes(op: FileOperation) usize {
        return if (op.previous_content) |content| content.len else 0;
    }

    fn freeOperation(alloc: Allocator, op: FileOperation) void {
        mem_utils.free(alloc, op.path);
        if (op.previous_content) |content| mem_utils.free(alloc, content);
    }
};

fn traceUnavailable(
    op: FileOperation,
    stage: []const u8,
    err: anyerror,
) void {
    telemetry.event(
        .err,
        "undo",
        "undo_unavailable",
        .{},
        "kind={s} path_bytes={d} stage={s} error={s}",
        .{ @tagName(op.kind), op.path.len, stage, @errorName(err) },
    );
}

fn tmpPath(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, dir, "");
    defer mem_utils.free(alloc, root);
    return std.fs.path.join(alloc, &.{ root, name });
}

fn expectMissing(path: []const u8) !void {
    if (std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{})) |file| {
        file.close(io_mod.getIo());
        return error.FileStillExists;
    } else |_| {}
}

const FileSizeLimitGuard = struct {
    saved_limit: std.posix.rlimit,
    saved_action: std.posix.Sigaction,

    fn restore(self: FileSizeLimitGuard) void {
        std.posix.setrlimit(.FSIZE, self.saved_limit) catch {};
        std.posix.sigaction(std.posix.SIG.XFSZ, &self.saved_action, null);
    }
};

fn limitFileSizeForTest(bytes: u64) !FileSizeLimitGuard {
    var saved_action: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, &.{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, &saved_action);
    errdefer std.posix.sigaction(std.posix.SIG.XFSZ, &saved_action, null);

    const saved_limit = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = bytes, .max = saved_limit.max });
    return .{ .saved_limit = saved_limit, .saved_action = saved_action };
}

test "pushOperation evicts the oldest operation with stable ordering" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    for (0..ChangeTracker.max_stack_size + 1) |i| {
        try tracker.pushOperation(alloc, .{
            .kind = .write,
            .path = try std.fmt.allocPrint(alloc, "/tracked/file-{d}", .{i}),
            .previous_content = null,
            .timestamp_ms = @intCast(i),
        });
    }

    try std.testing.expectEqual(ChangeTracker.max_stack_size, tracker.operationCount());
    var observed = try tracker.snapshot(alloc);
    defer observed.deinit(alloc);
    try std.testing.expectEqualStrings("/tracked/file-1", observed.operations[0].path);
    try std.testing.expectEqualStrings("/tracked/file-100", observed.operations[observed.operations.len - 1].path);
}

test "pushOperation evicts oldest entries to honor byte budget while retaining newest" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    const chunk_len = 6 * 1024 * 1024;
    for (0..4) |i| {
        const content = try alloc.alloc(u8, chunk_len);
        errdefer alloc.free(content);
        @memset(content, @intCast('a' + i));
        try tracker.pushOperation(alloc, .{
            .kind = .edit,
            .path = try std.fmt.allocPrint(alloc, "/tracked/big-{d}", .{i}),
            .previous_content = content,
            .timestamp_ms = @intCast(i),
        });
    }

    try std.testing.expectEqual(@as(usize, 2), tracker.operationCount());
    try std.testing.expectEqual(chunk_len * 2, tracker.total_content_bytes);
    var observed = try tracker.snapshot(alloc);
    defer observed.deinit(alloc);
    try std.testing.expectEqualStrings("/tracked/big-2", observed.operations[0].path);
    try std.testing.expectEqualStrings("/tracked/big-3", observed.operations[1].path);

    // A single operation larger than the byte budget evicts older entries but still retains itself.
    const oversized = try alloc.alloc(u8, ChangeTracker.max_total_bytes + 1);
    errdefer alloc.free(oversized);
    @memset(oversized, 'z');
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, "/tracked/oversized"),
        .previous_content = oversized,
        .timestamp_ms = 99,
    });
    try std.testing.expectEqual(@as(usize, 1), tracker.operationCount());
    try std.testing.expectEqual(ChangeTracker.max_total_bytes + 1, tracker.total_content_bytes);
    const last = (try tracker.lastPath(alloc)).?;
    defer alloc.free(last);
    try std.testing.expectEqualStrings("/tracked/oversized", last);
}

test "undoLast restores previous content for write and edit operations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "restore.txt");
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};

    try test_env.writeAbsoluteFile(path, "modified");
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "original"),
        .timestamp_ms = 1,
    });

    const result = tracker.undoLast(alloc);
    switch (result) {
        .restored => |restored_path| {
            defer alloc.free(restored_path);
            try std.testing.expectEqualStrings(path, restored_path);
        },
        else => return error.ExpectedRestore,
    }

    const content = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("original", content);
}

test "undoLast deletes new write and edit operations and treats an already absent file as deleted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { kind: OperationKind, name: []const u8, present: bool }{
        .{ .kind = .edit, .name = "new.txt", .present = true },
        .{ .kind = .write, .name = "already-absent.txt", .present = false },
    };
    for (cases) |case| {
        const path = try tmpPath(alloc, tmp.dir, case.name);
        defer alloc.free(path);
        defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};
        if (case.present) try test_env.writeAbsoluteFile(path, "new content");

        var tracker: ChangeTracker = .{};
        defer tracker.deinit(alloc);
        try tracker.pushOperation(alloc, .{
            .kind = case.kind,
            .path = try alloc.dupe(u8, path),
            .previous_content = null,
            .timestamp_ms = 1,
        });

        switch (tracker.undoLast(alloc)) {
            .deleted => |deleted_path| {
                defer alloc.free(deleted_path);
                try std.testing.expectEqualStrings(path, deleted_path);
            },
            else => return error.ExpectedDelete,
        }
        try expectMissing(path);
    }
}

test "undoLast reports unavailable when a new file cannot be deleted" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "POSIX permissions are required");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "locked");
    const path = try tmpPath(alloc, tmp.dir, "locked/new.txt");
    defer alloc.free(path);
    try test_env.writeAbsoluteFile(path, "new content");

    const dir_path = try tmpPath(alloc, tmp.dir, "locked");
    defer alloc.free(dir_path);
    const dir_path_z = try alloc.dupeZ(u8, dir_path);
    defer alloc.free(dir_path_z);
    // Root bypasses directory permission bits, so the locked directory cannot deny the delete.
    if (std.c.geteuid() == 0) return test_tier.skip(.platform_unsupported, "root bypasses directory permission denial");
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(dir_path_z.ptr, 0o500));
    defer _ = std.c.chmod(dir_path_z.ptr, 0o700);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = null,
        .timestamp_ms = 1,
    });

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported_path| {
            defer alloc.free(reported_path);
            try std.testing.expectEqualStrings(path, reported_path);
        },
        .restored, .deleted => |unexpected_path| {
            alloc.free(unexpected_path);
            return error.ExpectedUnavailable;
        },
        .empty => return error.ExpectedUnavailable,
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.operationCount());

    const survived = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings("new content", survived);
}

test "undoLast pops before filesystem restore failures, reports them, and does not create parents" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "missing-parent/file.txt");
    defer alloc.free(path);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "content"),
        .timestamp_ms = 1,
    });

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.operationCount());
    try expectMissing(path);
    // The stack is empty now, which is a different answer from a failed restore.
    try std.testing.expect(tracker.undoLast(alloc) == .empty);
}

test "undoLast leaves the original file intact when the restore write fails" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "POSIX file size limits are required");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "restore-target.txt");
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};

    const current = "bytes the user still has on disk";
    try test_env.writeAbsoluteFile(path, current);

    const preimage = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(preimage);
    @memset(preimage, 'R');

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, preimage),
        .timestamp_ms = 1,
    });

    // Fail every write past 4 KiB, without the file-size signal killing the test process.
    const file_size_guard = try limitFileSizeForTest(4096);
    defer file_size_guard.restore();

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }

    const survived = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings(current, survived);
}

test "undo refuses a file whose directory denies writes and leaves it intact" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "POSIX permissions are required");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "locked");
    const path = try tmpPath(alloc, tmp.dir, "locked/file.txt");
    defer alloc.free(path);
    try test_env.writeAbsoluteFile(path, "current bytes");

    const dir_path = try tmpPath(alloc, tmp.dir, "locked");
    defer alloc.free(dir_path);
    const dir_path_z = try alloc.dupeZ(u8, dir_path);
    defer alloc.free(dir_path_z);
    // Root bypasses directory permission bits, so the locked directory cannot deny the restore.
    if (std.c.geteuid() == 0) return test_tier.skip(.platform_unsupported, "root bypasses directory permission denial");
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(dir_path_z.ptr, 0o500));
    defer _ = std.c.chmod(dir_path_z.ptr, 0o700);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "preimage bytes"),
        .timestamp_ms = 1,
    });

    // The file cannot be replaced atomically here, and a direct overwrite could
    // leave it half replaced, so undo reports that it could not act.
    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        .restored, .deleted => |unexpected_path| {
            alloc.free(unexpected_path);
            return error.ExpectedUnavailable;
        },
        .empty => return error.ExpectedUnavailable,
    }
    const survived = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings("current bytes", survived);
}

test "undo restore cannot be redirected by a symlink introduced after capture" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const recorded_path = try tmpPath(alloc, tmp.dir, "recorded.txt");
    defer alloc.free(recorded_path);
    const redirect_target = try tmpPath(alloc, tmp.dir, "redirect-target.txt");
    defer alloc.free(redirect_target);
    try test_env.writeAbsoluteFile(recorded_path, "current bytes");
    try test_env.writeAbsoluteFile(redirect_target, "must stay untouched");

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, recorded_path),
        .previous_content = try alloc.dupe(u8, "preimage bytes"),
        .timestamp_ms = 1,
    });

    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), recorded_path);
    tmp.dir.symLink(std.testing.io, redirect_target, "recorded.txt", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is not permitted"),
        else => return err,
    };

    switch (tracker.undoLast(alloc)) {
        .restored => |restored| alloc.free(restored),
        else => return error.ExpectedRestore,
    }

    const restored_stat = try tmp.dir.statFile(io_mod.getIo(), "recorded.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, restored_stat.kind);
    const restored = try test_env.readAbsoluteFile(alloc, recorded_path, 1024 * 1024);
    defer alloc.free(restored);
    try std.testing.expectEqualStrings("preimage bytes", restored);
    const untouched = try test_env.readAbsoluteFile(alloc, redirect_target, 1024 * 1024);
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings("must stay untouched", untouched);
}

test "session journal undoes root B then root A after their commit observations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "shared.txt");
    defer alloc.free(path);
    var journal: ChangeTracker = .{};
    defer journal.deinit(alloc);

    // Root A and root B borrow the session journal, never its operation storage.
    // Their timestamps deliberately disagree with observation order.
    {
        const root_a = &journal;
        try test_env.writeAbsoluteFile(path, "root A");
        try root_a.pushOperation(alloc, .{
            .kind = .write,
            .path = try alloc.dupe(u8, path),
            .previous_content = try alloc.dupe(u8, "original"),
            .timestamp_ms = 20,
        });
    }
    {
        const root_b = &journal;
        try test_env.writeAbsoluteFile(path, "root B");
        try root_b.pushOperation(alloc, .{
            .kind = .edit,
            .path = try alloc.dupe(u8, path),
            .previous_content = try alloc.dupe(u8, "root A"),
            .timestamp_ms = 10,
        });
    }

    try std.testing.expectEqual(@as(usize, 2), journal.operationCount());
    const undo_b = journal.undoLast(alloc);
    defer undo_b.deinit(alloc);
    try std.testing.expect(undo_b == .restored);
    const after_b = try test_env.readAbsoluteFile(alloc, path, 1024);
    defer alloc.free(after_b);
    try std.testing.expectEqualStrings("root A", after_b);

    const undo_a = journal.undoLast(alloc);
    defer undo_a.deinit(alloc);
    try std.testing.expect(undo_a == .restored);
    const after_a = try test_env.readAbsoluteFile(alloc, path, 1024);
    defer alloc.free(after_a);
    try std.testing.expectEqualStrings("original", after_a);
    try std.testing.expect(journal.undoLast(alloc) == .empty);
}

const ConcurrentJournalRoot = struct {
    journal: *ChangeTracker,
    start: *std.Io.Semaphore,
    root: usize,
    failure: ?anyerror = null,

    // Four roots still race through repeated append/snapshot cycles. Retention
    // capacity is covered separately; this fixture must retain every preimage.
    const observations_per_root = 4;

    fn run(self: *ConcurrentJournalRoot) void {
        self.start.waitUncancelable(std.testing.io);
        self.observe() catch |err| {
            self.failure = err;
        };
    }

    fn observe(self: *ConcurrentJournalRoot) !void {
        const alloc = std.testing.allocator;
        for (0..observations_per_root) |index| {
            {
                const path = try std.fmt.allocPrint(alloc, "/root-{d}/file-{d}", .{ self.root, index });
                errdefer alloc.free(path);
                const previous = try alloc.dupe(u8, path);
                errdefer alloc.free(previous);
                try self.journal.pushOperation(alloc, .{
                    .kind = .edit,
                    .path = path,
                    .previous_content = previous,
                    .timestamp_ms = @intCast(self.root * observations_per_root + index),
                });
            }

            // Another root can append while this independent snapshot is read.
            try self.inspect();
        }
    }

    fn inspect(self: *ConcurrentJournalRoot) !void {
        var observed = try self.journal.snapshot(std.testing.allocator);
        defer observed.deinit(std.testing.allocator);
        for (observed.operations) |operation| {
            try std.testing.expectEqualStrings(operation.path, operation.previous_content.?);
        }
        try std.testing.expect(self.journal.operationCount() <= ChangeTracker.max_stack_size);
    }
};

test "concurrent root commit observations preserve every preimage and each root order" {
    const alloc = std.testing.allocator;
    var journal: ChangeTracker = .{};
    defer journal.deinit(alloc);
    var start: std.Io.Semaphore = .{ .permits = 0 };
    var roots = [_]ConcurrentJournalRoot{
        .{ .journal = &journal, .start = &start, .root = 0 },
        .{ .journal = &journal, .start = &start, .root = 1 },
        .{ .journal = &journal, .start = &start, .root = 2 },
        .{ .journal = &journal, .start = &start, .root = 3 },
    };
    var threads: [roots.len]std.Thread = undefined;
    var started: usize = 0;
    errdefer {
        for (0..started) |_| start.post(std.testing.io);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&threads, &roots) |*thread, *root| {
        thread.* = try std.Thread.spawn(.{}, ConcurrentJournalRoot.run, .{root});
        started += 1;
    }
    for (threads) |_| start.post(std.testing.io);
    for (threads) |thread| thread.join();
    started = 0;
    for (roots) |root| if (root.failure) |err| return err;

    var observed = try journal.snapshot(alloc);
    defer observed.deinit(alloc);
    try std.testing.expectEqual(roots.len * ConcurrentJournalRoot.observations_per_root, observed.operations.len);
    var next_index = [_]usize{0} ** roots.len;
    for (observed.operations) |operation| {
        const sequence: usize = @intCast(operation.timestamp_ms);
        const root = sequence / ConcurrentJournalRoot.observations_per_root;
        const index = sequence % ConcurrentJournalRoot.observations_per_root;
        try std.testing.expect(root < roots.len);
        try std.testing.expectEqual(next_index[root], index);
        next_index[root] += 1;
        var path_buffer: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&path_buffer, "/root-{d}/file-{d}", .{ root, index });
        try std.testing.expectEqualStrings(expected, operation.path);
        try std.testing.expectEqualStrings(expected, operation.previous_content.?);
    }
    for (next_index) |count| try std.testing.expectEqual(ConcurrentJournalRoot.observations_per_root, count);
}

test "session reset clears shared history without invalidating snapshots or undo results" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "reset.txt");
    defer alloc.free(path);
    var journal: ChangeTracker = .{};
    defer journal.deinit(alloc);
    for (0..2) |index| {
        try journal.pushOperation(alloc, .{
            .kind = .write,
            .path = try alloc.dupe(u8, path),
            .previous_content = null,
            .timestamp_ms = @intCast(index),
        });
    }
    var observed = try journal.snapshot(alloc);
    defer observed.deinit(alloc);
    const result = journal.undoLast(alloc);
    defer result.deinit(alloc);
    try std.testing.expect(result == .deleted);

    // A session reset can free the remaining entry before /undo formats its path.
    journal.clear(alloc);
    try std.testing.expectEqual(@as(usize, 0), journal.operationCount());
    try std.testing.expect(journal.undoLast(alloc) == .empty);
    try std.testing.expectEqualStrings(path, result.deleted);
    try std.testing.expectEqual(@as(usize, 2), observed.operations.len);
    for (observed.operations) |operation| try std.testing.expectEqualStrings(path, operation.path);

    try journal.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "new session"),
        .timestamp_ms = 3,
    });
    const next = journal.undoLast(alloc);
    defer next.deinit(alloc);
    try std.testing.expect(next == .restored);
    const content = try test_env.readAbsoluteFile(alloc, path, 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("new session", content);
    try std.testing.expect(journal.undoLast(alloc) == .empty);
}
