const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const ignored_dirs = @import("ignored_dirs.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const default_candidate_cap: usize = 100_000;
const default_git_stdout_limit: usize = 32 * 1024 * 1024;
pub const max_relative_path_bytes: usize = 2048;

pub const Source = enum {
    git,
    recursive,
};

const CapReason = enum {
    candidate_cap,
};

pub const Options = struct {
    candidate_cap: usize = default_candidate_cap,
    git_stdout_limit: usize = default_git_stdout_limit,
    ignored_names: []const []const u8 = ignored_dirs.ignored_directory_names,
    excluded_absolute_roots: []const []const u8 = &.{},
    force_fallback: bool = false,
    include_untracked: bool = false,
    only_untracked: bool = false,
    include_hidden: bool = false,
    sort_paths: bool = false,
    git_worktree_is_authoritative: bool = false,
};

pub const Result = struct {
    files: []const []const u8,
    source: Source,
    candidate_cap: usize,
    incomplete: bool = false,
    cap_reason: ?CapReason = null,
    skipped_overlong: usize = 0,
    /// A selected Git list failed before the unchanged recursive fallback.
    /// Consumers preserving a previous snapshot can distinguish this from a
    /// successful empty Git listing without changing discovery policy.
    git_failed: bool = false,
};

/// One step's immutable discovery snapshots, keyed by root bytes and every
/// Options value (including ignored-name length, order, and bytes).
/// Concurrent discover calls share both successful results and discovery
/// errors. Returned slices belong to this memo until deinit; finish all calls
/// and result readers before deinitializing it. This does not authorize access.
pub const DiscoveryMemo = struct {
    arena: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        root: []const u8,
        options: Options,
        outcome: anyerror!Result,
    };

    pub fn init(backing_allocator: Allocator) DiscoveryMemo {
        return .{ .arena = std.heap.ArenaAllocator.init(backing_allocator) };
    }

    pub fn deinit(self: *DiscoveryMemo) void {
        self.arena.deinit();
    }

    pub fn discover(self: *DiscoveryMemo, absolute_root: []const u8, options: Options) anyerror!Result {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.root, absolute_root) and optionsEqual(entry.options, options)) {
                return entry.outcome;
            }
        }

        const arena = self.arena.allocator();
        // Reserve and own the key before computing, so even a discovery error
        // can be published without another allocation. Holding the lock also
        // protects the arena and makes concurrent identical requests wait.
        try self.entries.ensureUnusedCapacity(arena, 1);
        const owned_root = try arena.dupe(u8, absolute_root);
        const owned_names = try arena.alloc([]const u8, options.ignored_names.len);
        for (options.ignored_names, 0..) |name, index| {
            owned_names[index] = try arena.dupe(u8, name);
        }
        const owned_excluded = try arena.alloc([]const u8, options.excluded_absolute_roots.len);
        for (options.excluded_absolute_roots, 0..) |excluded, index| {
            owned_excluded[index] = try arena.dupe(u8, excluded);
        }
        var owned_options = options;
        owned_options.ignored_names = owned_names;
        owned_options.excluded_absolute_roots = owned_excluded;
        const outcome: anyerror!Result = discoverWithStop(arena, owned_root, owned_options, null, trustedGitExecutable());
        self.entries.appendAssumeCapacity(.{ .root = owned_root, .options = owned_options, .outcome = outcome });
        return outcome;
    }

    fn optionsEqual(a: Options, b: Options) bool {
        inline for (std.meta.fields(Options)) |field| {
            if (comptime !std.mem.eql(u8, field.name, "ignored_names") and
                !std.mem.eql(u8, field.name, "excluded_absolute_roots"))
            {
                if (@field(a, field.name) != @field(b, field.name)) return false;
            }
        }
        if (a.ignored_names.len != b.ignored_names.len) return false;
        for (a.ignored_names, b.ignored_names) |a_name, b_name| {
            if (!std.mem.eql(u8, a_name, b_name)) return false;
        }
        if (a.excluded_absolute_roots.len != b.excluded_absolute_roots.len) return false;
        for (a.excluded_absolute_roots, b.excluded_absolute_roots) |a_root, b_root| {
            if (!std.mem.eql(u8, a_root, b_root)) return false;
        }
        return true;
    }
};

const DirectoryResult = struct {
    directories: []const []const u8,
    source: Source,
    candidate_cap: usize,
    incomplete: bool = false,
    cap_reason: ?CapReason = null,
    skipped_overlong: usize = 0,
};

pub fn discover(arena: Allocator, workspace_root: []const u8, options: Options) !Result {
    return discoverWithStop(arena, workspace_root, options, null, trustedGitExecutable());
}

pub fn discoverCancellable(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: *std.atomic.Value(bool),
) !Result {
    return discoverWithStop(arena, workspace_root, options, stop_requested, trustedGitExecutable());
}

pub fn discoverDirectoriesCancellable(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: *std.atomic.Value(bool),
) !DirectoryResult {
    return discoverDirectoriesWithStop(arena, workspace_root, options, stop_requested, trustedGitExecutable());
}

fn discoverWithStop(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    git_executable: ?[]const u8,
) !Result {
    try checkCanceled(stop_requested);
    if (workspace_root.len == 0 or
        (options.excluded_absolute_roots.len > 0 and pathing.isWithinAnyDir(workspace_root, options.excluded_absolute_roots)))
    {
        return .{
            .files = &.{},
            .source = .recursive,
            .candidate_cap = options.candidate_cap,
        };
    }
    var git_failed = false;

    if (!options.force_fallback) git: {
        const executable = git_executable orelse {
            telemetry.log(.warn, "core", .{}, "workspace file discovery trusted Git unavailable; falling back root_bytes={d}", .{workspace_root.len});
            break :git;
        };
        if (gitRawList(arena, workspace_root, options, stop_requested, executable)) |raw| {
            const parsed = try parseRawList(arena, workspace_root, raw, .git, options);
            if (options.only_untracked or
                options.git_worktree_is_authoritative or
                parsed.files.len > 0 or
                parsed.incomplete or
                parsed.skipped_overlong > 0)
            {
                return parsed;
            }
            telemetry.log(.warn, "core", .{}, "workspace file discovery git returned no candidates; falling back root_bytes={d}", .{workspace_root.len});
        } else |err| {
            if (err == error.Canceled) return error.Canceled;
            git_failed = try hasGitMetadata(arena, workspace_root);
            if (options.git_worktree_is_authoritative and git_failed) {
                return error.GitFileListFailed;
            }
            telemetry.log(.warn, "core", .{}, "workspace file discovery falling back root_bytes={d} err={s}", .{ workspace_root.len, @errorName(err) });
        }
    }

    var result = try walkWorkspace(arena, workspace_root, options, stop_requested);
    result.git_failed = git_failed;
    return result;
}

fn discoverDirectoriesWithStop(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    git_executable: ?[]const u8,
) !DirectoryResult {
    try checkCanceled(stop_requested);
    if (workspace_root.len == 0 or
        (options.excluded_absolute_roots.len > 0 and pathing.isWithinAnyDir(workspace_root, options.excluded_absolute_roots)))
    {
        return .{
            .directories = &.{},
            .source = .recursive,
            .candidate_cap = options.candidate_cap,
        };
    }

    if (!options.force_fallback) git: {
        const executable = git_executable orelse {
            telemetry.log(.warn, "core", .{}, "workspace directory discovery trusted Git unavailable; falling back root_bytes={d}", .{workspace_root.len});
            break :git;
        };
        if (gitRawIgnoredDirectoryList(arena, workspace_root, options, stop_requested, executable)) |raw| {
            var ignored_paths = try parseRawIgnoredDirectories(arena, raw);
            defer ignored_paths.deinit(arena);
            var git_options = options;
            git_options.ignored_names = &.{".git"};
            return walkWorkspaceDirectories(arena, workspace_root, git_options, stop_requested, &ignored_paths, .git);
        } else |err| {
            if (err == error.Canceled) return error.Canceled;
            if (options.git_worktree_is_authoritative and try hasGitMetadata(arena, workspace_root)) {
                return error.GitFileListFailed;
            }
            telemetry.log(.warn, "core", .{}, "workspace directory discovery falling back root_bytes={d} err={s}", .{ workspace_root.len, @errorName(err) });
        }
    }

    return walkWorkspaceDirectories(arena, workspace_root, options, stop_requested, null, .recursive);
}

fn hasGitMetadata(alloc: Allocator, workspace_root: []const u8) !bool {
    var current = workspace_root;
    while (current.len > 0) {
        if (try hasGitMarker(alloc, current)) return true;
        const parent = std.fs.path.dirname(current) orelse return false;
        if (std.mem.eql(u8, parent, current)) return false;
        current = parent;
    }
    return false;
}

/// A `.git` file (worktree or submodule link) counts as metadata; a `.git`
/// directory counts only when it holds `HEAD`, so an empty or stray `.git`
/// directory that Git itself rejects does not block the recursive fallback.
fn hasGitMarker(alloc: Allocator, dir_path: []const u8) !bool {
    const marker = try std.fs.path.join(alloc, &.{ dir_path, ".git" });
    defer mem_utils.free(alloc, marker);
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), marker, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    if (stat.kind != .directory) return true;
    const head = try std.fs.path.join(alloc, &.{ marker, "HEAD" });
    defer mem_utils.free(alloc, head);
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), head, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

fn gitTrackedFilesArgv(git_executable: []const u8) [5][]const u8 {
    return .{ git_executable, "--no-optional-locks", "ls-files", "-z", "--cached" };
}

fn gitTrackedAndOtherFilesArgv(git_executable: []const u8) [7][]const u8 {
    return .{ git_executable, "--no-optional-locks", "ls-files", "-z", "--cached", "--others", "--exclude-standard" };
}

fn gitOtherFilesArgv(git_executable: []const u8) [6][]const u8 {
    return .{ git_executable, "--no-optional-locks", "ls-files", "-z", "--others", "--exclude-standard" };
}

fn gitIgnoredDirectoriesArgv(git_executable: []const u8) [8][]const u8 {
    return .{ git_executable, "--no-optional-locks", "ls-files", "-z", "--others", "--ignored", "--directory", "--exclude-standard" };
}

fn gitRawList(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    git_executable: []const u8,
) ![]u8 {
    const tracked_argv = gitTrackedFilesArgv(git_executable);
    const tracked_and_other_argv = gitTrackedAndOtherFilesArgv(git_executable);
    const other_argv = gitOtherFilesArgv(git_executable);
    const argv: []const []const u8 = if (options.only_untracked)
        &other_argv
    else if (options.include_untracked)
        &tracked_and_other_argv
    else
        &tracked_argv;
    return runGitRawList(arena, workspace_root, argv, options.git_stdout_limit, stop_requested);
}

fn gitRawIgnoredDirectoryList(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    git_executable: []const u8,
) ![]u8 {
    const argv = gitIgnoredDirectoriesArgv(git_executable);
    return runGitRawList(arena, workspace_root, &argv, options.git_stdout_limit, stop_requested);
}

/// Untracked Git-ignored paths under `workspace_root`, relative to it. A fully
/// ignored directory is listed once, without its trailing separator. Null when
/// trusted Git is unavailable or cannot list the root (not in a worktree, or
/// the root itself is ignored). Slices borrow from `arena`.
pub fn gitIgnoredPaths(arena: Allocator, workspace_root: []const u8) !?[]const []const u8 {
    const executable = trustedGitExecutable() orelse return null;
    const argv = gitIgnoredDirectoriesArgv(executable);
    const raw = runGitRawList(arena, workspace_root, &argv, default_git_stdout_limit, null) catch |err| {
        telemetry.log(.warn, "core", .{}, "workspace ignored path discovery failed err={s}", .{@errorName(err)});
        return null;
    };
    var paths: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, raw, 0);
    while (entries.next()) |entry| {
        const path = std.mem.trimEnd(u8, entry, "/");
        if (path.len > 0) try paths.append(arena, path);
    }
    return paths.items;
}

fn runGitRawList(
    arena: Allocator,
    workspace_root: []const u8,
    argv: []const []const u8,
    stdout_limit: usize,
    stop_requested: ?*std.atomic.Value(bool),
) ![]u8 {
    const run_options: std.process.RunOptions = .{
        .argv = argv,
        .cwd = .{ .path = workspace_root },
        .stdout_limit = std.Io.Limit.limited(stdout_limit),
        .stderr_limit = std.Io.Limit.limited(1024),
    };
    telemetry.log(.debug, "core", .{}, "workspace file discovery process spawning thread={d}", .{std.Thread.getCurrentId()});
    const result = if (stop_requested) |stop|
        runCancellable(arena, run_options, stop) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                telemetry.log(.warn, "core", .{}, "workspace file discovery process failed err={s}", .{@errorName(err)});
                return error.GitFileListFailed;
            },
        }
    else
        std.process.run(arena, io_mod.getIo(), run_options) catch |err| {
            telemetry.log(.warn, "core", .{}, "workspace file discovery process failed err={s}", .{@errorName(err)});
            return error.GitFileListFailed;
        };
    defer mem_utils.free(arena, result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0) return result.stdout;
            mem_utils.free(arena, result.stdout);
            return error.GitFileListFailed;
        },
        else => {
            mem_utils.free(arena, result.stdout);
            return error.GitFileListFailed;
        },
    }
}

pub fn trustedGitExecutable() ?[]const u8 {
    const candidates = switch (builtin.os.tag) {
        .windows => &[_][]const u8{
            "C:\\Program Files\\Git\\cmd\\git.exe",
            "C:\\Program Files\\Git\\bin\\git.exe",
        },
        else => &[_][]const u8{
            "/usr/bin/git",
            "/bin/git",
            "/usr/local/bin/git",
            "/opt/homebrew/bin/git",
            "/opt/local/bin/git",
            "/run/current-system/sw/bin/git",
        },
    };
    for (candidates) |candidate| {
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), candidate, .{ .follow_symlinks = true }) catch continue;
        if (stat.kind == .file) return candidate;
    }
    return null;
}

/// Bounded process collection shared by FileIndex discovery and live browse.
/// One deadline covers pipe draining AND process exit: EOF is not exit.
fn runCancellable(
    alloc: Allocator,
    options: std.process.RunOptions,
    stop_requested: *std.atomic.Value(bool),
) !std.process.RunResult {
    return runCancellableWithSystem(alloc, io_mod.getIo(), options, stop_requested, NativeProcessSystem{});
}

fn runCancellableWithSystem(
    alloc: Allocator,
    zio: std.Io,
    options: std.process.RunOptions,
    stop_requested: *std.atomic.Value(bool),
    system: anytype,
) !std.process.RunResult {
    try checkCanceled(stop_requested);
    const deadline: std.Io.Timeout = if (options.timeout == .none)
        .{ .deadline = io_mod.awakeDeadlineAfterMs(8000) }
    else
        options.timeout.toDeadline(zio);
    try checkRunControl(zio, stop_requested, system.deadlineExpired(zio, deadline));
    var child = try std.process.spawn(zio, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .disable_aslr = options.disable_aslr,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // Own the whole collection on POSIX, including any Git helper that
        // inherits the pipes; a canceled loader must not leave descendants.
        .pgid = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) null else 0,
    });
    defer cleanupProcess(zio, &child, system);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, zio, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    var reader_active = true;
    defer if (reader_active) multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    const poll_timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .{ .nanoseconds = 8_000_000 }, .clock = .awake },
    };
    while (true) {
        try checkRunControl(zio, stop_requested, system.deadlineExpired(zio, deadline));
        const keep_reading = if (multi_reader.fill(options.reserve_amount, poll_timeout))
            true
        else |err| switch (err) {
            error.EndOfStream => false,
            error.Timeout => true,
            else => |e| return e,
        };
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (!keep_reading) break;
    }
    try multi_reader.checkAnyError();
    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer mem_utils.free(alloc, stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    errdefer mem_utils.free(alloc, stderr);
    // Join pending reads before reclaiming the child pipes, on every path.
    multi_reader.deinit();
    reader_active = false;
    while (true) {
        try checkRunControl(zio, stop_requested, system.deadlineExpired(zio, deadline));
        if (try system.poll(zio, &child)) |term| {
            try checkRunControl(zio, stop_requested, system.deadlineExpired(zio, deadline));
            return .{ .term = term, .stdout = stdout, .stderr = stderr };
        }
        try zio.sleep(.fromMilliseconds(8), .awake);
    }
}

fn checkRunControl(zio: std.Io, stop: *std.atomic.Value(bool), deadline_expired: bool) !void {
    try checkCanceled(stop);
    try zio.checkCancel();
    if (deadline_expired) return error.Timeout;
}

/// Only the runCancellable caller owns this Child: no waiter can reap its PID
/// or close its HANDLE while cleanup decides whether to signal. The injected
/// system is the native process boundary, specialized away in production.
const NativeProcessSystem = struct {
    fn deadlineExpired(_: NativeProcessSystem, zio: std.Io, deadline: std.Io.Timeout) bool {
        if (deadline.toDurationFromNow(zio)) |remaining| return remaining.raw.nanoseconds <= 0;
        return false;
    }

    fn poll(_: NativeProcessSystem, zio: std.Io, child: *std.process.Child) !?std.process.Child.Term {
        const id = child.id.?;
        if (comptime builtin.os.tag == .windows) {
            const windows = std.os.windows;
            const zero_timeout: windows.LARGE_INTEGER = 0;
            switch (windows.ntdll.NtWaitForSingleObject(id, .FALSE, &zero_timeout)) {
                windows.NTSTATUS.WAIT_0 => {
                    // The process has exited, and its handle stays owned until
                    // this same caller finishes the uncancelable final wait.
                    const previous = zio.swapCancelProtection(.blocked);
                    defer _ = zio.swapCancelProtection(previous);
                    return try child.wait(zio);
                },
                .TIMEOUT => return null,
                else => |status| return windows.unexpectedStatus(status),
            }
        } else if (comptime builtin.os.tag == .wasi) {
            // std.process.spawn does not implement children on WASI.
            unreachable;
        } else {
            // Portable nonblocking reap, as in the native clipboard runner.
            // There is no cancel point between reap and retiring the identity.
            var status: if (builtin.link_libc) c_int else u32 = undefined;
            const waited = std.posix.system.waitpid(id, &status, std.posix.W.NOHANG);
            switch (std.posix.errno(waited)) {
                .SUCCESS => {
                    if (waited == 0) return null;
                    std.debug.assert(waited == @as(@TypeOf(waited), @intCast(id)));
                    child.id = null;
                    closeProcessStreams(zio, child);
                    return std.Io.Threaded.statusToTerm(@bitCast(status));
                },
                .INTR => return null,
                .CHILD => {
                    // Ownership was already lost; never signal a released PID.
                    child.id = null;
                    closeProcessStreams(zio, child);
                    return error.ProcessWaitFailed;
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    fn hardKill(_: NativeProcessSystem, child: *std.process.Child) void {
        const id = child.id.?;
        if (comptime builtin.os.tag == .windows) {
            _ = std.os.windows.ntdll.NtTerminateProcess(id, @enumFromInt(1));
        } else if (comptime builtin.os.tag != .wasi) {
            std.posix.kill(-id, .KILL) catch {};
        }
    }
};

fn closeProcessStreams(zio: std.Io, child: *std.process.Child) void {
    if (child.stdin) |stdin| stdin.close(zio);
    if (child.stdout) |stdout| stdout.close(zio);
    if (child.stderr) |stderr| stderr.close(zio);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
}

fn cleanupProcess(zio: std.Io, child: *std.process.Child, system: anytype) void {
    const previous = zio.swapCancelProtection(.blocked);
    defer _ = zio.swapCancelProtection(previous);
    if (child.id != null) {
        // A live process (or its unreaped zombie) still reserves this identity.
        // Signal first, then reap/close on the same caller without interruption.
        system.hardKill(child);
        _ = child.wait(zio) catch {};
    }
}

fn checkCanceled(stop_requested: ?*std.atomic.Value(bool)) !void {
    if (stop_requested) |stop| {
        if (stop.load(.seq_cst)) return error.Canceled;
    }
}

fn parseRawList(arena: Allocator, workspace_root: []const u8, raw: []const u8, source: Source, options: Options) !Result {
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(arena);

    var incomplete = false;
    var skipped_overlong: usize = 0;
    const sep: u8 = if (std.mem.findScalar(u8, raw, 0) != null) 0 else '\n';
    var iter = std.mem.splitScalar(u8, raw, sep);
    while (iter.next()) |entry| {
        const trimmed = if (sep == '\n') std.mem.trimEnd(u8, entry, "\r") else entry;
        if (trimmed.len == 0) continue;
        if (!options.include_hidden and pathContainsHiddenDirectoryComponent(trimmed)) continue;
        if (source != .git and pathContainsIgnoredDir(options.ignored_names, trimmed)) continue;
        if (try isExcludedAbsolutePath(arena, workspace_root, trimmed, options.excluded_absolute_roots)) continue;
        if (trimmed.len > max_relative_path_bytes) {
            skipped_overlong += 1;
            continue;
        }
        if (files.items.len >= options.candidate_cap) {
            incomplete = true;
            break;
        }

        try files.append(arena, try mem_utils.dupe(arena, trimmed));
    }
    if (options.sort_paths) sortPathList(files.items);

    return .{
        .files = try files.toOwnedSlice(arena),
        .source = source,
        .candidate_cap = options.candidate_cap,
        .incomplete = incomplete,
        .cap_reason = if (incomplete) .candidate_cap else null,
        .skipped_overlong = skipped_overlong,
    };
}

const PathSet = std.StringHashMapUnmanaged(void);

fn parseRawIgnoredDirectories(arena: Allocator, raw: []const u8) !PathSet {
    var ignored: PathSet = .empty;
    errdefer ignored.deinit(arena);
    const separator: u8 = if (std.mem.findScalar(u8, raw, 0) != null) 0 else '\n';
    var entries = std.mem.splitScalar(u8, raw, separator);
    while (entries.next()) |entry| {
        const trimmed = if (separator == '\n') std.mem.trimEnd(u8, entry, "\r") else entry;
        if (trimmed.len == 0 or !std.fs.path.isSep(trimmed[trimmed.len - 1])) continue;

        var path_end = trimmed.len;
        while (path_end > 0 and std.fs.path.isSep(trimmed[path_end - 1])) : (path_end -= 1) {}
        if (path_end == 0) continue;
        const path = trimmed[0..path_end];
        if (ignored.contains(path)) continue;
        const owned = try mem_utils.dupe(arena, path);
        errdefer mem_utils.free(arena, owned);
        try ignored.put(arena, owned, {});
    }
    return ignored;
}

fn walkWorkspace(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
) !Result {
    const walked = try walkWorkspacePaths(arena, workspace_root, options, stop_requested, .files, null);
    return .{
        .files = walked.paths,
        .source = .recursive,
        .candidate_cap = options.candidate_cap,
        .incomplete = walked.incomplete,
        .cap_reason = if (walked.incomplete) .candidate_cap else null,
        .skipped_overlong = walked.skipped_overlong,
    };
}

fn walkWorkspaceDirectories(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    ignored_paths: ?*const PathSet,
    source: Source,
) !DirectoryResult {
    const walked = try walkWorkspacePaths(arena, workspace_root, options, stop_requested, .directories, ignored_paths);
    return .{
        .directories = walked.paths,
        .source = source,
        .candidate_cap = options.candidate_cap,
        .incomplete = walked.incomplete,
        .cap_reason = if (walked.incomplete) .candidate_cap else null,
        .skipped_overlong = walked.skipped_overlong,
    };
}

const WalkTarget = enum {
    files,
    directories,
};

const WalkResult = struct {
    paths: []const []const u8,
    incomplete: bool,
    skipped_overlong: usize,
};

fn walkWorkspacePaths(
    arena: Allocator,
    workspace_root: []const u8,
    options: Options,
    stop_requested: ?*std.atomic.Value(bool),
    target: WalkTarget,
    ignored_paths: ?*const PathSet,
) !WalkResult {
    try checkCanceled(stop_requested);
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(arena);

    var root = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), workspace_root, .{ .iterate = true });

    var stack: std.ArrayList(FrameEntry) = .empty;
    defer {
        for (stack.items) |*entry| {
            entry.dir.close(io_mod.getIo());
            if (!entry.retain_prefix) mem_utils.free(arena, entry.prefix);
        }
        stack.deinit(arena);
    }

    {
        errdefer root.close(io_mod.getIo());
        const initial_prefix = try mem_utils.dupe(arena, "");
        errdefer mem_utils.free(arena, initial_prefix);
        try stack.append(arena, .{ .dir = root, .prefix = initial_prefix, .iter = root.iterate() });
    }

    var incomplete = false;
    var skipped_overlong: usize = 0;
    while (stack.items.len > 0) {
        try checkCanceled(stop_requested);
        var top = &stack.items[stack.items.len - 1];
        const maybe_entry = try top.iter.next(io_mod.getIo());

        if (maybe_entry) |entry| {
            try checkCanceled(stop_requested);
            switch (entry.kind) {
                .file, .sym_link => {
                    if (target != .files) continue;
                    if (isIgnoredName(options.ignored_names, entry.name)) continue;
                    const rel = try joinRelative(arena, top.prefix, entry.name);
                    if (try isExcludedAbsolutePath(arena, workspace_root, rel, options.excluded_absolute_roots) or
                        (entry.kind == .sym_link and try isExcludedSymlinkTarget(arena, workspace_root, rel, options.excluded_absolute_roots)))
                    {
                        mem_utils.free(arena, rel);
                        continue;
                    }
                    if (paths.items.len >= options.candidate_cap) {
                        mem_utils.free(arena, rel);
                        incomplete = true;
                        break;
                    }
                    if (rel.len > max_relative_path_bytes) {
                        mem_utils.free(arena, rel);
                        skipped_overlong += 1;
                        continue;
                    }
                    try paths.append(arena, rel);
                },
                .directory => {
                    if (!options.include_hidden and isHiddenName(entry.name)) continue;
                    if (isIgnoredName(options.ignored_names, entry.name)) continue;
                    const new_prefix = try joinRelative(arena, top.prefix, entry.name);
                    errdefer mem_utils.free(arena, new_prefix);
                    if (try isExcludedAbsolutePath(arena, workspace_root, new_prefix, options.excluded_absolute_roots)) {
                        mem_utils.free(arena, new_prefix);
                        continue;
                    }
                    if (ignored_paths) |ignored| {
                        if (ignored.contains(new_prefix)) {
                            mem_utils.free(arena, new_prefix);
                            continue;
                        }
                    }
                    if (target == .directories and paths.items.len >= options.candidate_cap) {
                        mem_utils.free(arena, new_prefix);
                        incomplete = true;
                        break;
                    }
                    if (target == .directories and new_prefix.len > max_relative_path_bytes) {
                        mem_utils.free(arena, new_prefix);
                        skipped_overlong += 1;
                        continue;
                    }
                    const retain_prefix = target == .directories;
                    if (retain_prefix) try paths.append(arena, new_prefix);
                    var sub = try top.dir.openDir(io_mod.getIo(), entry.name, .{ .iterate = true });
                    errdefer sub.close(io_mod.getIo());
                    try stack.append(arena, .{
                        .dir = sub,
                        .prefix = new_prefix,
                        .iter = sub.iterate(),
                        .retain_prefix = retain_prefix,
                    });
                },
                else => {},
            }
        } else {
            var popped = stack.pop().?;
            popped.dir.close(io_mod.getIo());
            if (!popped.retain_prefix) mem_utils.free(arena, popped.prefix);
        }
    }

    if (options.sort_paths) sortPathList(paths.items);

    return .{
        .paths = try paths.toOwnedSlice(arena),
        .incomplete = incomplete,
        .skipped_overlong = skipped_overlong,
    };
}

pub fn sortPathList(paths: [][]const u8) void {
    sort_utils.sort([]const u8, paths, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
}

const FrameEntry = struct {
    dir: std.Io.Dir,
    prefix: []u8,
    iter: std.Io.Dir.Iterator,
    retain_prefix: bool = false,
};

fn joinRelative(arena: Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return mem_utils.dupe(arena, name);
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
}

pub fn pathContainsIgnoredDir(ignored: []const []const u8, path: []const u8) bool {
    var it = std.fs.path.componentIterator(path);
    while (it.next()) |component| {
        if (isIgnoredName(ignored, component.name)) return true;
    }
    return false;
}

pub fn pathContainsHiddenDirectoryComponent(path: []const u8) bool {
    var rest = path;
    while (std.mem.findScalar(u8, rest, '/')) |slash| {
        const component = rest[0..slash];
        if (isHiddenName(component)) return true;
        rest = rest[slash + 1 ..];
    }
    return false;
}

fn isHiddenName(name: []const u8) bool {
    return name.len > 1 and name[0] == '.';
}

pub fn isIgnoredName(ignored: []const []const u8, name: []const u8) bool {
    for (ignored) |entry| {
        if (std.mem.eql(u8, name, entry)) return true;
    }
    return false;
}

pub fn isExcludedAbsolutePath(
    arena: Allocator,
    workspace_root: []const u8,
    relative_path: []const u8,
    excluded_roots: []const []const u8,
) !bool {
    if (excluded_roots.len == 0 or workspace_root.len == 0) return false;
    var stack_buf: [std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    const joined = std.fs.path.join(fba.allocator(), &.{ workspace_root, relative_path }) catch |err| switch (err) {
        error.OutOfMemory => {
            const heap_joined = try std.fs.path.join(arena, &.{ workspace_root, relative_path });
            defer mem_utils.free(arena, heap_joined);
            return pathing.isWithinAnyDir(heap_joined, excluded_roots);
        },
    };
    return pathing.isWithinAnyDir(joined, excluded_roots);
}

pub fn isExcludedSymlinkTarget(
    arena: Allocator,
    workspace_root: []const u8,
    relative_path: []const u8,
    excluded_roots: []const []const u8,
) !bool {
    if (excluded_roots.len == 0 or workspace_root.len == 0) return false;
    const abs_path = try std.fs.path.join(arena, &.{ workspace_root, relative_path });
    defer mem_utils.free(arena, abs_path);
    if (io_mod.realpathAlloc(arena, abs_path)) |resolved| {
        defer mem_utils.free(arena, resolved);
        return pathing.isWithinAnyDir(resolved, excluded_roots);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = std.Io.Dir.cwd().readLink(io_mod.getIo(), abs_path, &link_buf) catch return false;
    const target = link_buf[0..target_len];
    const parent = std.fs.path.dirname(abs_path) orelse workspace_root;
    const resolved_target = if (std.fs.path.isAbsolute(target))
        try std.fs.path.resolve(arena, &.{target})
    else
        try std.fs.path.resolve(arena, &.{ parent, target });
    defer mem_utils.free(arena, resolved_target);
    return pathing.isWithinAnyDir(resolved_target, excluded_roots);
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try dir.createFile(std.testing.io, path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn containsPath(files: []const []const u8, needle: []const u8) bool {
    for (files) |path| {
        if (std.mem.eql(u8, path, needle)) return true;
    }
    return false;
}

test "workspace glob discovery memo computes parallel identical requests once" {
    if (comptime builtin.single_threaded) return test_tier.skip(.platform_unsupported, "concurrent discovery requires threads");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "src/main.zig", "main\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var memo = DiscoveryMemo.init(alloc);
    defer memo.deinit();

    const Request = struct {
        memo: *DiscoveryMemo,
        root: []const u8,
        start: *std.Io.Event,
        ready: std.Io.Event = .unset,
        outcome: anyerror!Result = error.NotStarted,

        fn run(self: *@This()) void {
            const io = io_mod.getIo();
            self.ready.set(io);
            self.start.waitUncancelable(io);
            self.outcome = self.memo.discover(self.root, .{ .force_fallback = true });
        }
    };
    const io = io_mod.getIo();
    var start: std.Io.Event = .unset;
    var requests: [8]Request = undefined;
    var threads: [requests.len]std.Thread = undefined;
    {
        var started: usize = 0;
        defer {
            start.set(io);
            for (threads[0..started]) |thread| thread.join();
        }
        for (&requests, 0..) |*request, index| {
            request.* = .{ .memo = &memo, .root = root, .start = &start };
            threads[index] = try std.Thread.spawn(.{}, Request.run, .{request});
            started += 1;
        }
        for (&requests) |*request| {
            try request.ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        }
    }

    const first = try requests[0].outcome;
    try std.testing.expectEqual(@as(usize, 1), first.files.len);
    try std.testing.expectEqualStrings("src/main.zig", first.files[0]);
    for (&requests) |*request| {
        const result = try request.outcome;
        try std.testing.expect(first.files.ptr == result.files.ptr);
        try std.testing.expect(first.files[0].ptr == result.files[0].ptr);
    }
    try std.testing.expectEqual(@as(usize, 1), memo.entries.items.len);
}

test "workspace glob discovery memo distinguishes every option and ignored-name length order and bytes" {
    try test_tier.requireSlow();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.zig", "main\n");
    // Keep the force_fallback=false case from discovering a parent Git repo.
    try writeTestFile(tmp.dir, ".git", "gitdir: /definitely/missing/reirin-memo-git\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var memo = DiscoveryMemo.init(alloc);
    defer memo.deinit();

    const options: Options = .{
        .candidate_cap = 16,
        .force_fallback = true,
        .ignored_names = &.{ "ignored-one", "ignored-two" },
    };
    const first = try memo.discover(root, options);
    try std.testing.expect(containsPath(first.files, "main.zig"));
    inline for (std.meta.fields(Options)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "ignored_names")) {
            var different = options;
            if (comptime field.type == usize) {
                @field(different, field.name) += 1;
            } else if (comptime field.type == bool) {
                @field(different, field.name) = !@field(different, field.name);
            } else if (comptime std.mem.eql(u8, field.name, "excluded_absolute_roots")) {
                different.excluded_absolute_roots = &.{"/definitely/missing/reirin-memo-excluded"};
            } else {
                @compileError("add a distinct value for this discovery option");
            }
            const result = try memo.discover(root, different);
            try std.testing.expect(result.files.len > 0);
            try std.testing.expect(first.files.ptr != result.files.ptr);
            const repeated = try memo.discover(root, different);
            try std.testing.expect(result.files.ptr == repeated.files.ptr);
        }
    }
    const ignored_variants = [_][]const []const u8{
        &.{"ignored-one"},
        &.{ "ignored-two", "ignored-one" },
        &.{ "ignored-one", "ignored-new" },
    };
    for (ignored_variants) |names| {
        var different = options;
        different.ignored_names = names;
        const result = try memo.discover(root, different);
        try std.testing.expect(first.files.ptr != result.files.ptr);
        const repeated = try memo.discover(root, different);
        try std.testing.expect(result.files.ptr == repeated.files.ptr);
    }
    try std.testing.expectEqual(std.meta.fields(Options).len + ignored_variants.len, memo.entries.items.len);
}

test "workspace glob discovery memo owns key buffers and shares byte-equivalent ignored names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.zig", "main\n");
    try writeTestFile(tmp.dir, "ignored-one/hidden.zig", "ignored\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const root_copy = try alloc.dupe(u8, root);
    defer alloc.free(root_copy);
    var name_one = "ignored-one".*;
    var name_two = "ignored-two".*;
    var names = [_][]const u8{ &name_one, &name_two };
    var memo = DiscoveryMemo.init(alloc);
    defer memo.deinit();

    const first = try memo.discover(root_copy, .{ .force_fallback = true, .ignored_names = &names });
    const equivalent = try memo.discover(root, .{ .force_fallback = true, .ignored_names = &.{ "ignored-one", "ignored-two" } });
    try std.testing.expect(first.files.ptr == equivalent.files.ptr);
    @memset(root_copy, 'x');
    name_one[0] = 'x';
    name_two[0] = 'x';
    names[0] = "changed";
    names[1] = "names";

    const retained = try memo.discover(root, .{ .force_fallback = true, .ignored_names = &.{ "ignored-one", "ignored-two" } });
    try std.testing.expect(first.files.ptr == retained.files.ptr);
    try std.testing.expectEqual(@as(usize, 1), retained.files.len);
    try std.testing.expectEqualStrings("main.zig", retained.files[0]);
    try std.testing.expectEqual(@as(usize, 1), memo.entries.items.len);

    const other_root = try std.fs.path.join(alloc, &.{ root, "ignored-one" });
    defer alloc.free(other_root);
    const other = try memo.discover(other_root, .{ .force_fallback = true, .ignored_names = &.{ "ignored-one", "ignored-two" } });
    try std.testing.expect(first.files.ptr != other.files.ptr);
    try std.testing.expectEqualStrings("hidden.zig", other.files[0]);
}

test "workspace glob discovery memo retains discovery errors until deinit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const parent = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(parent);
    const root = try std.fs.path.join(alloc, &.{ parent, "created-later" });
    defer alloc.free(root);
    var memo = DiscoveryMemo.init(alloc);
    defer memo.deinit();

    try std.testing.expectError(error.FileNotFound, memo.discover(root, .{ .force_fallback = true }));
    try writeTestFile(tmp.dir, "created-later/main.zig", "main\n");
    try std.testing.expectError(error.FileNotFound, memo.discover(root, .{ .force_fallback = true }));
    try std.testing.expectEqual(@as(usize, 1), memo.entries.items.len);
    const different = try memo.discover(root, .{ .force_fallback = true, .sort_paths = true });
    try std.testing.expectEqual(@as(usize, 1), different.files.len);
    try std.testing.expectEqualStrings("main.zig", different.files[0]);
}

test "workspace directory provider parses only ignored directory entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var ignored = try parseRawIgnoredDirectories(
        arena_state.allocator(),
        "ignored-dir/\x00ignored.txt\x00nested/ignored/\x00",
    );
    defer ignored.deinit(arena_state.allocator());

    try std.testing.expect(ignored.contains("ignored-dir"));
    try std.testing.expect(ignored.contains("nested/ignored"));
    try std.testing.expect(!ignored.contains("ignored.txt"));
}

test "workspace file provider parses raw git lists with cap hidden filtering and overlong skipping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const capped = try parseRawList(arena_state.allocator(), "", "a.zig\x00b.zig\x00c.zig\x00", .git, .{ .candidate_cap = 2 });
    try std.testing.expectEqual(@as(usize, 2), capped.files.len);
    try std.testing.expect(capped.incomplete);
    try std.testing.expectEqual(CapReason.candidate_cap, capped.cap_reason.?);
    try std.testing.expectEqualStrings("a.zig", capped.files[0]);
    try std.testing.expectEqualStrings("b.zig", capped.files[1]);

    const raw = "build/script.ts\x00.eslint-plugin-local/rule.ts\x00src/.esbuild.ts\x00src/main.ts\x00";
    const result = try parseRawList(arena_state.allocator(), "", raw, .git, .{});
    try std.testing.expectEqual(@as(usize, 3), result.files.len);
    try std.testing.expect(containsPath(result.files, "build/script.ts"));
    try std.testing.expect(containsPath(result.files, "src/.esbuild.ts"));
    try std.testing.expect(containsPath(result.files, "src/main.ts"));
    try std.testing.expect(!containsPath(result.files, ".eslint-plugin-local/rule.ts"));

    const long_path = try std.testing.allocator.alloc(u8, max_relative_path_bytes + 1);
    defer std.testing.allocator.free(long_path);
    @memset(long_path, 'a');
    const overlong_raw = try std.mem.concat(std.testing.allocator, u8, &.{ "kept.zig\x00", long_path, "\x00also-kept.zig\x00" });
    defer std.testing.allocator.free(overlong_raw);
    const overlong = try parseRawList(arena_state.allocator(), "", overlong_raw, .git, .{});
    try std.testing.expectEqual(@as(usize, 2), overlong.files.len);
    try std.testing.expectEqual(@as(usize, 1), overlong.skipped_overlong);
    try std.testing.expect(containsPath(overlong.files, "kept.zig"));
    try std.testing.expect(containsPath(overlong.files, "also-kept.zig"));
}

test "workspace file provider recursive fallback skips ignored directories and does not recurse symlink directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "src/main.zig", "main\n");
    try writeTestFile(tmp.dir, "src/nested/lib.zig", "lib\n");
    try writeTestFile(tmp.dir, "node_modules/pkg/ignored.zig", "ignored\n");
    try writeTestFile(tmp.dir, ".zig-cache/o/ignored.o", "ignored\n");
    const has_symlinks = builtin.os.tag != .windows;
    if (has_symlinks) {
        try writeTestFile(tmp.dir, "real/inside.txt", "inside\n");
        try tmp.dir.symLink(std.testing.io, "real", "linked", .{ .is_directory = true });
    }

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discover(arena_state.allocator(), root, .{ .force_fallback = true });

    try std.testing.expectEqual(Source.recursive, result.source);
    try std.testing.expect(containsPath(result.files, "src/main.zig"));
    try std.testing.expect(containsPath(result.files, "src/nested/lib.zig"));
    try std.testing.expect(!containsPath(result.files, "node_modules/pkg/ignored.zig"));
    try std.testing.expect(!containsPath(result.files, ".zig-cache/o/ignored.o"));
    if (has_symlinks) {
        try std.testing.expect(containsPath(result.files, "linked"));
        try std.testing.expect(!containsPath(result.files, "linked/inside.txt"));
    }
}

test "workspace directory provider fallback includes nested empty directories and skips ignored roots" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "empty/deep");
    try tmp.dir.createDirPath(std.testing.io, ".hidden/empty");
    try tmp.dir.createDirPath(std.testing.io, "ignored-dir/deep");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverDirectoriesWithStop(
        arena_state.allocator(),
        root,
        .{
            .force_fallback = true,
            .include_hidden = true,
            .ignored_names = &.{"ignored-dir"},
        },
        null,
        null,
    );

    try std.testing.expectEqual(Source.recursive, result.source);
    try std.testing.expect(containsPath(result.directories, ".hidden"));
    try std.testing.expect(containsPath(result.directories, ".hidden/empty"));
    try std.testing.expect(containsPath(result.directories, "empty"));
    try std.testing.expect(containsPath(result.directories, "empty/deep"));
    try std.testing.expect(!containsPath(result.directories, "ignored-dir"));
}

test "workspace directory provider honors its cap and cancellation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "first", .default_dir);
    try tmp.dir.createDir(std.testing.io, "second", .default_dir);

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverDirectoriesWithStop(
        arena_state.allocator(),
        root,
        .{ .candidate_cap = 1, .force_fallback = true },
        null,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), result.directories.len);
    try std.testing.expect(result.incomplete);
    try std.testing.expectEqual(CapReason.candidate_cap, result.cap_reason.?);

    var stop_requested = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Canceled,
        discoverDirectoriesWithStop(arena_state.allocator(), root, .{ .force_fallback = true }, &stop_requested, null),
    );
}

test "workspace file provider treats empty successful git result as authoritative" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return test_tier.skip(.platform_unsupported, "Git fixtures require POSIX support");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "untracked.txt", "not tracked\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try runGitForTest(alloc, root, &.{ "git", "init", "--quiet" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverWithStop(
        arena_state.allocator(),
        root,
        .{ .git_worktree_is_authoritative = true },
        null,
        "git",
    );

    try std.testing.expectEqual(Source.git, result.source);
    try std.testing.expectEqual(@as(usize, 0), result.files.len);
}

test "workspace file provider walks a Git worktree when no trusted Git executable is available" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, ".git", .default_dir);
    try writeTestFile(tmp.dir, "fallback.txt", "fallback\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverWithStop(
        arena_state.allocator(),
        root,
        .{ .git_worktree_is_authoritative = true },
        null,
        null,
    );

    try std.testing.expectEqual(Source.recursive, result.source);
    try std.testing.expect(containsPath(result.files, "fallback.txt"));
}

test "workspace file provider does not recurse after a selected Git executable fails" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "process spawning is unavailable on WASI");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, ".git", "gitdir: /missing\n");
    try writeTestFile(tmp.dir, "untracked.txt", "not tracked\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expectError(
        error.GitFileListFailed,
        discoverWithStop(
            arena_state.allocator(),
            root,
            .{ .git_worktree_is_authoritative = true },
            null,
            "/definitely/missing/reirin-git",
        ),
    );
}

test "workspace git marker ignores an empty .git directory but accepts real metadata" {
    if (comptime builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "filesystem fixtures are unavailable on WASI");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "stray/.git");
    try tmp.dir.createDirPath(io_mod.getIo(), "repo/.git");
    try writeTestFile(tmp.dir, "repo/.git/HEAD", "ref: refs/heads/main\n");
    try writeTestFile(tmp.dir, "linked/.git", "gitdir: /elsewhere\n");
    try tmp.dir.createDirPath(io_mod.getIo(), "plain");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    for ([_]struct { name: []const u8, expected: bool }{
        .{ .name = "stray", .expected = false },
        .{ .name = "repo", .expected = true },
        .{ .name = "linked", .expected = true },
        .{ .name = "plain", .expected = false },
    }) |case| {
        const path = try std.fs.path.join(alloc, &.{ root, case.name });
        defer alloc.free(path);
        try std.testing.expectEqual(case.expected, try hasGitMarker(alloc, path));
    }
}

test "workspace file provider git result contains tracked files only" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return test_tier.skip(.platform_unsupported, "Git fixtures require POSIX support");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, ".gitignore", "ignored.txt\n");
    try writeTestFile(tmp.dir, "tracked.txt", "tracked\n");
    try writeTestFile(tmp.dir, ".hidden/tracked.txt", "hidden\n");
    try writeTestFile(tmp.dir, "ignored.txt", "ignored\n");
    try writeTestFile(tmp.dir, "untracked.txt", "untracked\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try runGitForTest(alloc, root, &.{ "git", "init", "--quiet" });
    try runGitForTest(alloc, root, &.{ "git", "add", ".gitignore", "tracked.txt", ".hidden/tracked.txt" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverWithStop(arena_state.allocator(), root, .{ .include_hidden = true }, null, "git");

    try std.testing.expectEqual(Source.git, result.source);
    try std.testing.expect(containsPath(result.files, ".gitignore"));
    try std.testing.expect(containsPath(result.files, "tracked.txt"));
    try std.testing.expect(containsPath(result.files, ".hidden/tracked.txt"));
    try std.testing.expect(!containsPath(result.files, "ignored.txt"));
    try std.testing.expect(!containsPath(result.files, "untracked.txt"));
}

test "workspace directory provider uses Git ignores without collapsing nested empty directories" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "Git fixtures require POSIX support");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, ".gitignore", "ignored-dir/\n");
    try tmp.dir.createDirPath(std.testing.io, "empty-dir");
    try tmp.dir.createDirPath(std.testing.io, "nested-empty/deep");
    try tmp.dir.createDirPath(std.testing.io, ".hidden/empty");
    try tmp.dir.createDirPath(std.testing.io, "ignored-dir/deep");
    try writeTestFile(tmp.dir, "build/tracked.txt", "tracked\n");

    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try runGitForTest(alloc, root, &.{ "git", "init", "--quiet" });
    try runGitForTest(alloc, root, &.{ "git", "add", "build/tracked.txt" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try discoverDirectoriesWithStop(
        arena_state.allocator(),
        root,
        .{ .include_hidden = true },
        null,
        "git",
    );

    try std.testing.expectEqual(Source.git, result.source);
    try std.testing.expect(containsPath(result.directories, ".hidden"));
    try std.testing.expect(containsPath(result.directories, ".hidden/empty"));
    try std.testing.expect(containsPath(result.directories, "empty-dir"));
    try std.testing.expect(containsPath(result.directories, "nested-empty"));
    try std.testing.expect(containsPath(result.directories, "nested-empty/deep"));
    try std.testing.expect(containsPath(result.directories, "build"));
    try std.testing.expect(!containsPath(result.directories, "ignored-dir"));
}

test "workspace file provider cancellable fallback stops before traversal" {
    var stop_requested = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Canceled,
        discoverCancellable(std.testing.allocator, "/unused", .{ .force_fallback = true }, &stop_requested),
    );
}

fn runGitForTest(alloc: Allocator, cwd: []const u8, argv: []const []const u8) !void {
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
}

test "workspace cancellable process deadline covers EOF to process exit" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX process fixtures are required");
    const DeadlineBoundary = struct {
        polls: usize = 0,
        kill_calls: usize = 0,
        observed_id: ?std.process.Child.Id = null,

        fn deadlineExpired(self: *@This(), _: std.Io, _: std.Io.Timeout) bool {
            // Advance the injected deadline only after EOF reaches native reap.
            return self.polls != 0;
        }

        fn poll(self: *@This(), zio: std.Io, child: *std.process.Child) !?std.process.Child.Term {
            self.polls += 1;
            self.observed_id = child.id;
            return (NativeProcessSystem{}).poll(zio, child);
        }

        fn hardKill(self: *@This(), child: *std.process.Child) void {
            self.kill_calls += 1;
            (NativeProcessSystem{}).hardKill(child);
        }
    };
    var boundary: DeadlineBoundary = .{};
    var stop: std.atomic.Value(bool) = .init(false);
    try std.testing.expectError(error.Timeout, runCancellableWithSystem(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; exec 1>&- 2>&-; exec /bin/sleep 60" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }, &stop, &boundary));
    try std.testing.expectEqual(@as(usize, 1), boundary.polls);
    try std.testing.expectEqual(@as(usize, 1), boundary.kill_calls);
    var status: if (builtin.link_libc) c_int else u32 = undefined;
    const waited = std.posix.system.waitpid(boundary.observed_id.?, &status, std.posix.W.NOHANG);
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(waited));
}

test "workspace cancellable process preserves successful exit after early pipe closure" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX process fixtures are required");
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try runCancellable(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "exec 1>&- 2>&-; exit 0" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }, &stop);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(@as(u8, 0), result.term.exited);
    try std.testing.expectEqual(@as(usize, 0), result.stdout.len);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
}

/// These tests retain real spawn/read/reap behavior, interposing only at the
/// native process boundary so stop can coincide exactly with identity release.
const ProcessStopBoundary = struct {
    stop: *std.atomic.Value(bool),
    boundary: enum { before_poll, after_cleanup },
    reached: std.Io.Event = .unset,
    stop_published: std.Io.Event = .unset,
    armed: bool = true,
    cleanup_observed: bool = false,
    kill_calls: usize = 0,
    kill_owned_identity: bool = false,
    observed_id: ?std.process.Child.Id = null,

    fn deadlineExpired(_: *ProcessStopBoundary, zio: std.Io, deadline: std.Io.Timeout) bool {
        return (NativeProcessSystem{}).deadlineExpired(zio, deadline);
    }

    fn requestStop(self: *ProcessStopBoundary, zio: std.Io) void {
        self.reached.waitUncancelable(zio);
        self.stop.store(true, .seq_cst);
        self.stop_published.set(zio);
    }

    fn pauseForStop(self: *ProcessStopBoundary, zio: std.Io) void {
        self.armed = false;
        self.reached.set(zio);
        self.stop_published.waitUncancelable(zio);
    }

    fn poll(self: *ProcessStopBoundary, zio: std.Io, child: *std.process.Child) !?std.process.Child.Term {
        self.observed_id = child.id;
        if (self.armed and self.boundary == .before_poll) self.pauseForStop(zio);
        const term = try (NativeProcessSystem{}).poll(zio, child);
        if (term != null and self.armed and self.boundary == .after_cleanup) {
            self.cleanup_observed = child.id == null and child.stdin == null and child.stdout == null and child.stderr == null;
            // This is the old wait cleanup-before-ready boundary: the child
            // has already been reaped/closed but the runner has no result yet.
            self.pauseForStop(zio);
        }
        return term;
    }

    fn hardKill(self: *ProcessStopBoundary, child: *std.process.Child) void {
        self.kill_calls += 1;
        self.kill_owned_identity = child.id != null;
        // Only the real owned child is ever signaled; no sentinel is used.
        (NativeProcessSystem{}).hardKill(child);
    }
};

test "workspace cancellable process stop at cleanup-before-ready never signals released identity" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "process spawning is unavailable on WASI");
    const zio = io_mod.getIo();
    var stop: std.atomic.Value(bool) = .init(false);
    var boundary: ProcessStopBoundary = .{ .stop = &stop, .boundary = .after_cleanup };
    const stopper = try std.Thread.spawn(.{}, ProcessStopBoundary.requestStop, .{ &boundary, zio });
    defer {
        boundary.reached.set(zio);
        stopper.join();
    }
    try std.testing.expectError(error.Canceled, runCancellableWithSystem(std.testing.allocator, zio, .{
        .argv = if (builtin.os.tag == .windows)
            &.{ "C:\\Windows\\System32\\cmd.exe", "/C", "echo collected-output & echo collected-error 1>&2 & exit /b 0" }
        else
            &.{ "/bin/sh", "-c", "printf collected-output; printf collected-error >&2; exit 0" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }, &stop, &boundary));
    try std.testing.expect(boundary.cleanup_observed);
    try std.testing.expectEqual(@as(usize, 0), boundary.kill_calls);
    if (comptime builtin.os.tag != .windows) {
        var status: if (builtin.link_libc) c_int else u32 = undefined;
        const waited = std.posix.system.waitpid(boundary.observed_id.?, &status, std.posix.W.NOHANG);
        try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(waited));
    }
}

test "workspace cancellable process stop before completion signals owned identity then reaps" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX process fixtures are required");
    const zio = io_mod.getIo();
    var stop: std.atomic.Value(bool) = .init(false);
    var boundary: ProcessStopBoundary = .{ .stop = &stop, .boundary = .before_poll };
    const stopper = try std.Thread.spawn(.{}, ProcessStopBoundary.requestStop, .{ &boundary, zio });
    defer {
        boundary.reached.set(zio);
        stopper.join();
    }
    try std.testing.expectError(error.Canceled, runCancellableWithSystem(std.testing.allocator, zio, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; exec 1>&- 2>&-; exec /bin/sleep 60" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }, &stop, &boundary));
    try std.testing.expect(!boundary.armed);
    try std.testing.expectEqual(@as(usize, 1), boundary.kill_calls);
    try std.testing.expect(boundary.kill_owned_identity);
    var status: if (builtin.link_libc) c_int else u32 = undefined;
    const waited = std.posix.system.waitpid(boundary.observed_id.?, &status, std.posix.W.NOHANG);
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(waited));
}

test "workspace discovery prunes excluded absolute roots symlinks and keys DiscoveryMemo by exclusions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, ".reirin/canary.txt", "secret\n");
    try writeTestFile(tmp.dir, ".reirin-sibling/ok.txt", "ok\n");
    try writeTestFile(tmp.dir, "agent/stderr.log", "secret\n");
    try writeTestFile(tmp.dir, "urgent/info.log", "ok\n");

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const excluded_reirin = try std.fs.path.join(arena, &.{ root, ".reirin" });
    const excluded_agent = try std.fs.path.join(arena, &.{ root, "agent" });

    if (comptime builtin.os.tag != .windows) {
        try tmp.dir.symLink(io_mod.getIo(), ".reirin/canary.txt", "link-to-canary.txt", .{});
    }

    var memo = DiscoveryMemo.init(alloc);
    defer memo.deinit();

    const unfiltered = try memo.discover(root, .{
        .force_fallback = true,
        .include_hidden = true,
        .sort_paths = true,
    });
    try std.testing.expect(containsPath(unfiltered.files, ".reirin/canary.txt"));
    try std.testing.expect(containsPath(unfiltered.files, "agent/stderr.log"));

    const excluded_roots = [_][]const u8{ excluded_reirin, excluded_agent };
    const filtered = try memo.discover(root, .{
        .force_fallback = true,
        .include_hidden = true,
        .sort_paths = true,
        .excluded_absolute_roots = &excluded_roots,
    });
    try std.testing.expect(!containsPath(filtered.files, ".reirin/canary.txt"));
    try std.testing.expect(!containsPath(filtered.files, "agent/stderr.log"));
    try std.testing.expect(!containsPath(filtered.files, "link-to-canary.txt"));
    try std.testing.expect(containsPath(filtered.files, ".reirin-sibling/ok.txt"));
    try std.testing.expect(containsPath(filtered.files, "urgent/info.log"));

    const raw_filtered = try parseRawList(arena, root, ".reirin/canary.txt\x00agent/stderr.log\x00urgent/info.log\x00", .git, .{
        .include_hidden = true,
        .excluded_absolute_roots = &excluded_roots,
    });
    try std.testing.expectEqual(@as(usize, 1), raw_filtered.files.len);
    try std.testing.expectEqualStrings("urgent/info.log", raw_filtered.files[0]);
}
