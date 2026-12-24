//! Persistent byte-level workspace checkpoints, independent of conversation state.
//!
//! Caller contract: stop ALL workspace writers (including other sessions, shells,
//! subagents and editors) throughout capture/prepare/restore, and hold its workspace
//! coordination lock, including against mount-topology changes. Confirmation belongs
//! to the caller; permission policy is enforced HERE through the mandatory final
//! checkpoint_policy.Policy argument of every public operation (see that module).
//! Linux requires statx mount identity (bind mounts share st_dev, so device
//! numbers alone are never trusted); Darwin uses filesystem ID plus mounted-on/
//! source names (not a generation ID).
//! This is not a filesystem snapshot or an atomic multi-file transaction. No API
//! here can freeze an external writer; stale-plan checks do not close that race.
//!
//! Policy: every workspace path (and its ancestors) is checked with require_read
//! before it is listed, inspected, hashed or copied, and before any stored entry
//! of a manifest or blob is decoded on its behalf. A read deny or unresolved ask
//! REFUSES the whole operation (never a silent exclusion that would make restore
//! delete or ignore the entry); the denied bytes are never copied into storage.
//! Restore re-evaluates the CURRENT policy for every change, including root and
//! directory modes, removals, replacements and staging paths, before the journal
//! or any workspace write, and again immediately before each individual write.
//! prepare/prepare_recovery also preflight it for early feedback, but a plan
//! carries no authority. Recovery APIs apply the same read checks.
//!
//! Scope: every entry except Git administrative entries, the supplied storage
//! directory, the actual HOME/.reirin profile directory, untracked Git-ignored
//! paths (outside a Git work tree: paths matched by the workspace's .gitignore
//! and .ignore files, see ignore_files.zig), hard-linked files, and oversized
//! directories (see `limits.dir_*`).
//! Ignored, hard-linked and oversized paths are recorded as protected
//! exclusions: never captured, and restore neither modifies nor deletes them.
//! No symlink is followed. Regular bytes, directories, link text and rwx modes
//! are preserved. Mount crossings, special files and special mode bits are
//! refused. Ownership, timestamps, ACLs and xattrs are NOT preserved.
//! Roots must be absolute, normalized, existing directories without symlink
//! components. Storage must be private (0700), and distinct from the workspace.
//! Artifacts are immutable, digest-addressed and private. A synced temporary is
//! published with atomic no-clobber rename; unsupported publication fails closed.
//! Every publisher syncs bytes before that rename, so an artifact name never
//! refers to unsynced bytes. Blob directory entries are not synced one by one:
//! the storage directory is synced once after a scan has published or found
//! every blob and before the manifest referencing them is published (which
//! syncs its own file and entry). An existing private blob of the expected size
//! is reused without re-reading it; every blob read verifies size and SHA-256.
//! Orphan temporaries are unreferenced. No garbage collection is performed.
//! Failed restores retain a durable journal and full recovery checkpoint. Use
//! list_journals/prepare_recovery, then ordinary confirmed restore. Only after
//! success may resolve_recovery mark the old journal recovered. Completed restore
//! receipts retain backups for optional undo; they are not pending recovery.
const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const test_tier = @import("test_tier");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");
const checkpoint_policy = @import("checkpoint_policy.zig");
const workspace_files = @import("workspace_files.zig");
const ignore_files = @import("ignore_files.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const magic = "REIRIN-WORKSPACE-1\n";
const private_file = io_mod.private_file_permissions;
const darwin_mount = if (builtin.os.tag == .macos) @cImport({
    @cInclude("sys/mount.h");
}) else struct {};
const journal_magic = "REIRIN-WORKSPACE-RESTORE-1\n";
const resolved_magic = "REIRIN-WORKSPACE-RECOVERED-1\nby=";
const MountIdentity = [32]u8;

/// Exhausting any bound fails the whole capture/preflight, never truncates it.
const limits = struct {
    pub const entries = 100_000;
    /// A directory whose retained subtree exceeds either bound is excluded
    /// whole. Deeper oversized directories are excluded first, so a parent is
    /// only excluded when its remaining content still exceeds the bound.
    pub const dir_entries = 20_000;
    pub const dir_bytes = 256 * 1024 * 1024;
    /// Entries visited while discovering Git entries and oversized directories.
    pub const discovery_entries = 1_000_000;
    pub const path_bytes = 4096;
    pub const depth = 128;
    pub const file_bytes = 64 * 1024 * 1024;
    pub const total_bytes = 1024 * 1024 * 1024;
    pub const manifest_bytes = 32 * 1024 * 1024;
    pub const journals = 4096;
    pub const storage_entries = 1_000_000;
};

pub const CheckpointRef = struct {
    /// Full SHA-256 hex digest of the versioned manifest, not a filesystem path.
    id: []const u8,

    pub fn deinit(self: *CheckpointRef, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        self.* = undefined;
    }
};

pub const CachedFile = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,
    ctime: std.Io.Timestamp,
    mode: u32,
    digest: Digest,
};

pub const ScanStats = struct {
    regular_file_reads: usize = 0,
    cache_hits: usize = 0,
    cache_misses: usize = 0,
};

/// In-memory metadata cache for incremental workspace captures. Bound to a
/// specific workspace root, storage root, mount identity, device, and root
/// inode; never persisted on disk and never trusted by prepare/restore.
pub const ScanCache = struct {
    workspace_root: []u8 = &.{},
    storage_root: []u8 = &.{},
    mount_identity: MountIdentity = @splat(0),
    device: u64 = 0,
    root_inode: u64 = 0,
    captured_at_ns: i96 = 0,
    entries: std.StringHashMapUnmanaged(CachedFile) = .empty,

    pub fn deinit(self: *ScanCache, alloc: Allocator) void {
        self.clear(alloc);
    }

    pub fn clear(self: *ScanCache, alloc: Allocator) void {
        var it = self.entries.keyIterator();
        while (it.next()) |key| mem_utils.free(alloc, key.*);
        self.entries.deinit(alloc);
        self.entries = .empty;
        if (self.workspace_root.len > 0) mem_utils.free(alloc, self.workspace_root);
        if (self.storage_root.len > 0) mem_utils.free(alloc, self.storage_root);
        self.* = .{};
    }

    pub fn matchesRoots(self: *const ScanCache, workspace_root: []const u8, storage_root: []const u8) bool {
        if (self.workspace_root.len == 0) return false;
        return std.mem.eql(u8, self.workspace_root, workspace_root) and
            std.mem.eql(u8, self.storage_root, storage_root);
    }

    fn matchesContext(self: *const ScanCache, ctx: Context) bool {
        return self.matchesRoots(ctx.root, ctx.store) and
            std.mem.eql(u8, &self.mount_identity, &ctx.mount_identity) and
            self.device == ctx.device and
            self.root_inode == ctx.inode;
    }

    fn replace(
        self: *ScanCache,
        alloc: Allocator,
        ctx: Context,
        captured_at_ns: i96,
        next_entries: *const std.StringHashMapUnmanaged(CachedFile),
    ) !void {
        var replacement: ScanCache = .{
            .workspace_root = try mem_utils.dupe(alloc, ctx.root),
            .storage_root = try mem_utils.dupe(alloc, ctx.store),
            .mount_identity = ctx.mount_identity,
            .device = ctx.device,
            .root_inode = ctx.inode,
            .captured_at_ns = captured_at_ns,
            .entries = .empty,
        };
        errdefer replacement.deinit(alloc);
        try replacement.entries.ensureTotalCapacity(alloc, next_entries.count());
        var it = next_entries.iterator();
        while (it.next()) |entry| {
            const owned_key = try mem_utils.dupe(alloc, entry.key_ptr.*);
            errdefer mem_utils.free(alloc, owned_key);
            replacement.entries.putAssumeCapacity(owned_key, entry.value_ptr.*);
        }
        self.clear(alloc);
        self.* = replacement;
    }
};

pub const Kind = enum(u8) { directory, file, symlink };

pub const Change = struct {
    path: []const u8,
    before: ?Kind,
    after: ?Kind,
};

pub const PreparedRestore = struct {
    arena: std.heap.ArenaAllocator,
    workspace_root: []const u8,
    storage_root: []const u8,
    target_id: []const u8,
    current_id: []const u8,
    /// Ephemeral mount binding for this preview, not persisted across reboot.
    mount_identity: MountIdentity,
    /// Borrowed from this plan. Includes mode-only changes. Raw path bytes;
    /// callers must terminal-escape these for display.
    changes: []const Change,
    /// Exact staging paths are planned before permission preflight. No policy
    /// authority is retained: callers supply current Policy again to restore.
    stages: []const Stage,

    pub fn deinit(self: *PreparedRestore) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const RestoreConsent = struct {
    user_confirmed: bool,
    writers_quiescent: bool,
};

const RestoreReceipt = struct {
    backup: CheckpointRef,
    /// Relative to storage_root; retained on success as well as failure.
    journal_name: []const u8,

    pub fn deinit(self: *RestoreReceipt, alloc: Allocator) void {
        self.backup.deinit(alloc);
        mem_utils.free(alloc, self.journal_name);
        self.* = undefined;
    }
};

pub const RestoreResult = union(enum) {
    restored: RestoreReceipt,
    /// An error after the journal was durable. The workspace may be partly
    /// restored. Preserve both named artifacts; do not resume writers blindly.
    recovery_required: struct { receipt: RestoreReceipt, cause: anyerror },

    pub fn deinit(self: *RestoreResult, alloc: Allocator) void {
        switch (self.*) {
            .restored => |*receipt| receipt.deinit(alloc),
            .recovery_required => |*failure| failure.receipt.deinit(alloc),
        }
        self.* = undefined;
    }
};

const JournalState = enum { incomplete, completed, recovered };

/// Strings are borrowed from JournalList. A completed journal's backup remains
/// available on demand; only incomplete journals require recovery attention.
pub const JournalInfo = struct {
    journal_name: []const u8,
    target_id: []const u8,
    backup_id: []const u8,
    state: JournalState = .incomplete,
    recovered_by: ?[]const u8 = null,
};

const JournalList = struct {
    arena: std.heap.ArenaAllocator,
    items: []const JournalInfo,

    fn has_incomplete(self: JournalList) bool {
        for (self.items) |item| if (item.state == .incomplete) return true;
        return false;
    }

    pub fn deinit(self: *JournalList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Stage = struct {
    target_path: []const u8,
    path: []const u8,
};

const Entry = struct {
    path: []const u8,
    kind: Kind,
    mode: u32 = 0,
    size: u64 = 0,
    digest: Digest = @splat(0),
    link: []const u8 = "",
};

const Manifest = struct {
    workspace_root: []const u8,
    device: u64,
    inode: u64,
    root_mode: u32,
    excluded: []const []const u8,
    entries: []const Entry,
};

// st_dev identifies a filesystem, not a mount. Linux bind mounts retain st_dev
// and inode numbers but have a different STATX_MNT_ID. Refuse platforms/kernels
// that cannot supply a mount identity rather than silently falling back to dev.
fn linux_mount_identity(fd: std.Io.File.Handle, name: [:0]const u8, flags: u32) !MountIdentity {
    const linux = std.os.linux;
    var stat = std.mem.zeroes(linux.Statx);
    while (true) {
        switch (linux.errno(linux.statx(fd, name, flags, .{ .MNT_ID = true, .MNT_ID_UNIQUE = true }, &stat))) {
            .SUCCESS => break,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .LOOP => return error.SymLinkLoop,
            .NOSYS, .INVAL, .OPNOTSUPP => return error.MountIdentityUnavailable,
            else => return error.MountIdentityFailed,
        }
    }
    if (!stat.mask.MNT_ID and !stat.mask.MNT_ID_UNIQUE) return error.MountIdentityUnavailable;
    // Prefer the non-recycled mount ID on kernels supporting it. The fallback
    // still distinguishes simultaneous same-device bind mounts.
    return hash(std.mem.asBytes(&stat.mnt_id));
}

fn mount_identity_fd(fd: std.Io.File.Handle) !MountIdentity {
    switch (builtin.os.tag) {
        .linux => return linux_mount_identity(fd, "", std.os.linux.AT.EMPTY_PATH),
        .macos => {
            var stat: darwin_mount.struct_statfs = std.mem.zeroes(darwin_mount.struct_statfs);
            while (darwin_mount.fstatfs(fd, &stat) != 0) {
                if (std.c.errno(-1) != .INTR) return error.MountIdentityFailed;
            }
            // A mounted-on path distinguishes mounts of the same filesystem.
            // Darwin exposes no Linux-like generation-unique mount identifier.
            var digest = std.crypto.hash.sha2.Sha256.init(.{});
            digest.update(std.mem.asBytes(&stat.f_fsid));
            digest.update(std.mem.sliceTo(&stat.f_mntonname, 0));
            digest.update(&.{0});
            digest.update(std.mem.sliceTo(&stat.f_mntfromname, 0));
            var result: MountIdentity = undefined;
            digest.final(&result);
            return result;
        },
        else => return error.MountIdentityUnavailable,
    }
}

fn require_same_mount(expected: MountIdentity, actual: MountIdentity) !void {
    if (!std.mem.eql(u8, &expected, &actual)) return error.MountBoundary;
}

fn check_mount_fd(ctx: Context, fd: std.Io.File.Handle) !void {
    try require_same_mount(ctx.mount_identity, try mount_identity_fd(fd));
    if (try pathing.descriptorDevice(fd) != ctx.device) return error.MountBoundary;
}

fn check_entry_mount(dir: std.Io.Dir, name: []const u8) !void {
    const parent_mount = try mount_identity_fd(dir.handle);
    try check_entry_mount_with_parent(dir, parent_mount, name);
}

fn check_entry_mount_with_parent(dir: std.Io.Dir, parent_mount: MountIdentity, name: []const u8) !void {
    if (comptime builtin.os.tag == .linux) {
        if (name.len > limits.path_bytes) return error.InvalidPath;
        var name_buffer: [limits.path_bytes + 1]u8 = undefined;
        @memcpy(name_buffer[0..name.len], name);
        name_buffer[name.len] = 0;
        try require_same_mount(parent_mount, try linux_mount_identity(dir.handle, name_buffer[0..name.len :0], std.os.linux.AT.SYMLINK_NOFOLLOW));
    } else {
        const stat = try dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
        if (stat.kind == .directory) {
            const child = try dir.openDir(io_mod.getIo(), name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io_mod.getIo());
            try require_same_mount(parent_mount, try mount_identity_fd(child.handle));
        } else if (stat.kind == .file) {
            const child = try dir.openFile(io_mod.getIo(), name, .{ .follow_symlinks = false, .allow_directory = false });
            defer child.close(io_mod.getIo());
            try require_same_mount(parent_mount, try mount_identity_fd(child.handle));
        }
        // Link objects are inspected without following their target.
    }
}

fn linux_device_id(major: u32, minor: u32) u64 {
    return (@as(u64, minor) & 0xff) |
        ((@as(u64, major) & 0xfff) << 8) |
        ((@as(u64, minor) & ~@as(u64, 0xff)) << 12) |
        ((@as(u64, major) & ~@as(u64, 0xfff)) << 32);
}

fn linux_statx_kind(stx_mode: u16) std.Io.File.Kind {
    return switch (stx_mode & std.os.linux.S.IFMT) {
        std.os.linux.S.IFDIR => .directory,
        std.os.linux.S.IFCHR => .character_device,
        std.os.linux.S.IFBLK => .block_device,
        std.os.linux.S.IFREG => .file,
        std.os.linux.S.IFIFO => .named_pipe,
        std.os.linux.S.IFLNK => .sym_link,
        std.os.linux.S.IFSOCK => .unix_domain_socket,
        else => .unknown,
    };
}

fn stat_from_linux_statx(stx: *const std.os.linux.Statx) std.Io.File.Stat {
    return .{
        .inode = stx.ino,
        .nlink = stx.nlink,
        .size = stx.size,
        .permissions = .fromMode(stx.mode),
        .kind = linux_statx_kind(stx.mode),
        .atime = if (!stx.mask.ATIME) null else .{
            .nanoseconds = @intCast(@as(i128, stx.atime.sec) * std.time.ns_per_s + stx.atime.nsec),
        },
        .mtime = .{ .nanoseconds = @intCast(@as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec) },
        .ctime = .{ .nanoseconds = @intCast(@as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec) },
        .block_size = if (stx.mask.BLOCKS) stx.blksize else 1,
    };
}

/// Inspects a directory entry without following symlinks and verifies its mount
/// identity and device against the parent directory and workspace context.
/// On Linux, a single statx syscall retrieves both basic stats and mount ID.
fn stat_entry_on_mount(ctx: Context, dir: std.Io.Dir, parent_mount: MountIdentity, name: []const u8) !std.Io.File.Stat {
    if (comptime builtin.os.tag == .linux) {
        if (name.len > limits.path_bytes) return error.InvalidPath;
        var name_buffer: [limits.path_bytes + 1]u8 = undefined;
        @memcpy(name_buffer[0..name.len], name);
        name_buffer[name.len] = 0;
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        var mask = linux.STATX.BASIC_STATS;
        mask.MNT_ID = true;
        mask.MNT_ID_UNIQUE = true;
        while (true) {
            switch (linux.errno(linux.statx(dir.handle, name_buffer[0..name.len :0], linux.AT.SYMLINK_NOFOLLOW, mask, &stx))) {
                .SUCCESS => break,
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .LOOP => return error.SymLinkLoop,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                .NOSYS, .INVAL, .OPNOTSUPP => return error.MountIdentityUnavailable,
                else => return error.MountIdentityFailed,
            }
        }
        if (!stx.mask.MNT_ID and !stx.mask.MNT_ID_UNIQUE) return error.MountIdentityUnavailable;
        try require_same_mount(parent_mount, hash(std.mem.asBytes(&stx.mnt_id)));
        if (linux_device_id(stx.dev_major, stx.dev_minor) != ctx.device) return error.MountBoundary;
        return stat_from_linux_statx(&stx);
    } else {
        const stat = try dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
        if (try pathing.directoryEntryDevice(dir, name) != ctx.device) return error.MountBoundary;
        if (stat.kind == .file) {
            const child = try dir.openFile(io_mod.getIo(), name, .{ .follow_symlinks = false, .allow_directory = false });
            defer child.close(io_mod.getIo());
            try require_same_mount(parent_mount, try mount_identity_fd(child.handle));
        }
        // Directories verify mount identity when opened in scan_dir; links are not followed.
        return stat;
    }
}

var test_clock_offset_ns: i96 = 0;

fn fs_clock_now_ns() i96 {
    const base: i96 = blk: {
        if (comptime builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var ts: linux.timespec = undefined;
            if (linux.errno(linux.clock_gettime(.REALTIME_COARSE, &ts)) == .SUCCESS) {
                break :blk @intCast(@as(i128, ts.sec) * std.time.ns_per_s + ts.nsec);
            }
        }
        break :blk std.Io.Timestamp.now(io_mod.getIo(), .real).nanoseconds;
    };
    return if (comptime builtin.is_test) base + test_clock_offset_ns else base;
}

fn is_racily_clean(stat: std.Io.File.Stat, prior_captured_at_ns: i96, current_clock_ns: i96) bool {
    if (current_clock_ns < prior_captured_at_ns) return true;
    const mtime_ns = stat.mtime.nanoseconds;
    const ctime_ns = stat.ctime.nanoseconds;
    if (mtime_ns >= prior_captured_at_ns or ctime_ns >= prior_captured_at_ns) return true;
    const ns_per_s: i96 = std.time.ns_per_s;
    const captured_sec = @divFloor(prior_captured_at_ns, ns_per_s);
    if (@mod(mtime_ns, ns_per_s) == 0 and @divFloor(mtime_ns, ns_per_s) >= captured_sec) return true;
    if (@mod(ctime_ns, ns_per_s) == 0 and @divFloor(ctime_ns, ns_per_s) >= captured_sec) return true;
    return false;
}

fn check_live_root(ctx: Context) !void {
    try ctx.require_read(".");
    const root = try io_mod.openDirAbsoluteNoFollow(ctx.root, .{ .iterate = true });
    defer root.close(io_mod.getIo());
    try check_mount_fd(ctx, root.handle);
    if ((try root.stat(io_mod.getIo())).inode != ctx.inode) return error.WorkspaceRootMismatch;
}

const Context = struct {
    workspace: std.Io.Dir,
    storage: std.Io.Dir,
    root: []const u8,
    store: []const u8,
    device: u64,
    inode: u64,
    mount_identity: MountIdentity,
    storage_mount_identity: MountIdentity,
    policy: checkpoint_policy.Policy,
    policy_allocator: Allocator,

    fn init(alloc: Allocator, root: []const u8, store: []const u8, policy: checkpoint_policy.Policy) !Context {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
        try validate_absolute(root);
        try validate_absolute(store);
        if (!std.mem.eql(u8, root, policy.workspace_root)) return error.CheckpointPolicyRootMismatch;
        try policy.require_read(alloc, ".");
        if (try path_in_git(root)) return error.ExcludedWorkspaceRoot;
        if (try path_in_git(store) or inside(store, root)) return error.InvalidStorageRoot;
        const workspace = try io_mod.openDirAbsoluteNoFollow(root, .{ .iterate = true });
        errdefer workspace.close(io_mod.getIo());
        const storage = try io_mod.openDirAbsoluteNoFollow(store, .{ .iterate = true });
        errdefer storage.close(io_mod.getIo());
        const ws_stat = try workspace.stat(io_mod.getIo());
        const store_stat = try storage.stat(io_mod.getIo());
        if (store_stat.permissions.toMode() & 0o777 != 0o700) return error.StorageNotPrivate;
        const actual_root = try io_mod.dirRealpathAlloc(alloc, workspace, ".");
        if (!std.mem.eql(u8, root, actual_root)) return error.InvalidRoot;
        const actual_store = try io_mod.dirRealpathAlloc(alloc, storage, ".");
        if (!std.mem.eql(u8, store, actual_store)) return error.InvalidStorageRoot;
        return .{
            .workspace = workspace,
            .storage = storage,
            .root = root,
            .store = store,
            .device = try pathing.descriptorDevice(workspace.handle),
            .inode = ws_stat.inode,
            .mount_identity = try mount_identity_fd(workspace.handle),
            .storage_mount_identity = try mount_identity_fd(storage.handle),
            .policy = policy,
            .policy_allocator = alloc,
        };
    }

    fn require_read(self: Context, relative: []const u8) !void {
        var path: []const u8 = if (relative.len == 0) "." else relative;
        if (!std.mem.eql(u8, path, ".")) try validate_relative(path);
        while (true) {
            try self.policy.require_read(self.policy_allocator, path);
            if (std.mem.eql(u8, path, ".")) break;
            path = std.fs.path.dirname(path) orelse ".";
        }
    }

    /// Checks read permission for a single validated path whose ancestors have
    /// already been verified during top-down traversal.
    fn require_read_entry(self: Context, relative: []const u8) !void {
        const path: []const u8 = if (relative.len == 0) "." else relative;
        try self.policy.require_read(self.policy_allocator, path);
    }

    fn require_mutation(self: Context, relative: []const u8) !void {
        try self.policy.require_mutation(self.policy_allocator, relative);
    }

    fn deinit(self: Context) void {
        self.workspace.close(io_mod.getIo());
        self.storage.close(io_mod.getIo());
    }
};

/// Allocates an owned reference. storage_root must already exist with mode 0700.
/// Caller must quiesce writers; scanning is not an instantaneous snapshot.
pub fn capture(alloc: Allocator, workspace_root: []const u8, storage_root: []const u8, policy: checkpoint_policy.Policy) !CheckpointRef {
    return capture_cached(alloc, workspace_root, storage_root, policy, null, null);
}

/// Like `capture`, optionally reusing and updating an in-memory `ScanCache`
/// bound to the same workspace root, storage root, mount identity, device, and
/// root inode. Invalidates the cache on root, storage, mount, or identity mismatch.
pub fn capture_cached(
    alloc: Allocator,
    workspace_root: []const u8,
    storage_root: []const u8,
    policy: checkpoint_policy.Policy,
    cache: ?*ScanCache,
    stats: ?*ScanStats,
) !CheckpointRef {
    if (cache) |c| {
        if (c.workspace_root.len > 0 and !c.matchesRoots(workspace_root, storage_root)) {
            c.clear(alloc);
        }
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena);
    const a = arena.allocator();
    const ctx = Context.init(a, workspace_root, storage_root, policy) catch |err| {
        if (cache) |c| {
            if (err == error.InvalidRoot or err == error.InvalidStorageRoot or err == error.MountBoundary or err == error.WorkspaceRootMismatch) {
                c.clear(alloc);
            }
        }
        return err;
    };
    defer ctx.deinit();
    const prior: ?*const ScanCache = if (cache) |c| blk: {
        if (!c.matchesContext(ctx)) {
            c.clear(alloc);
            break :blk null;
        }
        break :blk c;
    } else null;
    var next_entries: std.StringHashMapUnmanaged(CachedFile) = .empty;
    var captured_at_ns: i96 = 0;
    const manifest = scan_internal(
        a,
        ctx,
        prior,
        if (cache != null) &next_entries else null,
        &captured_at_ns,
        stats,
    ) catch |err| {
        if (cache) |c| {
            if (err == error.MountBoundary or err == error.WorkspaceRootMismatch) {
                c.clear(alloc);
            }
        }
        return err;
    };
    const id = try save_manifest(a, ctx.storage, manifest);
    const owned_id = try mem_utils.dupe(alloc, id);
    errdefer mem_utils.free(alloc, owned_id);
    if (cache) |c| {
        c.replace(alloc, ctx, captured_at_ns, &next_entries) catch {
            // Cache update is an optimization; clear stale state on OOM.
            c.clear(alloc);
        };
    }
    return .{ .id = owned_id };
}

/// Validates all target blobs and captures current state for a confirmation
/// preview. Preparation may write checkpoint artifacts, never workspace entries.
/// Replacing the current state requires restore with explicit caller consent.
pub fn prepare(alloc: Allocator, workspace_root: []const u8, storage_root: []const u8, target_id: []const u8, policy: checkpoint_policy.Policy) !PreparedRestore {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer mem_utils.deinit_arena(arena);
    const a = arena.allocator();
    const root = try mem_utils.dupe(a, workspace_root);
    const store = try mem_utils.dupe(a, storage_root);
    const ctx = try Context.init(a, root, store, policy);
    defer ctx.deinit();
    const target = try load_manifest(a, ctx, target_id);
    try preflight_blobs(a, ctx, target);
    const current = try scan(a, ctx);
    try protect_exclusions(target, current);
    const stages = try prepare_stages(a, current, target);
    try preflight_mutations(a, ctx, current, target, stages);
    const current_id = try save_manifest(a, ctx.storage, current);
    const owned_target = try mem_utils.dupe(a, target_id);
    const changes = try changes_between(a, current, target);
    // Move the arena only after the final allocation has updated its state.
    return .{ .arena = arena, .workspace_root = root, .storage_root = store, .target_id = owned_target, .current_id = current_id, .changes = changes, .mount_identity = ctx.mount_identity, .stages = stages };
}

/// Ordinary errors mean no workspace mutation was attempted. Once a durable
/// journal exists, failures return recovery_required with backup and journal.
/// Caller must hold the same coordination lock and stop writers for this entire
/// call. Flags attest caller action; they neither authorize policy nor stop jobs.
pub fn restore(alloc: Allocator, prepared: *const PreparedRestore, consent: RestoreConsent, policy: checkpoint_policy.Policy) !RestoreResult {
    return restore_internal(alloc, prepared, consent, null, policy);
}

fn restore_internal(alloc: Allocator, prepared: *const PreparedRestore, consent: RestoreConsent, fail_after: ?usize, policy: checkpoint_policy.Policy) !RestoreResult {
    if (!consent.user_confirmed) return error.ConfirmationRequired;
    if (!consent.writers_quiescent) return error.ActiveWriters;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena);
    const a = arena.allocator();
    const ctx = try Context.init(a, prepared.workspace_root, prepared.storage_root, policy);
    defer ctx.deinit();
    try require_same_mount(prepared.mount_identity, ctx.mount_identity);
    const target = try load_manifest(a, ctx, prepared.target_id);
    // Preflight every blob before touching the workspace, including unchanged files.
    try preflight_blobs(a, ctx, target);
    const current = try scan(a, ctx);
    try protect_exclusions(target, current);
    const backup_id = try save_manifest(a, ctx.storage, current);
    if (!std.mem.eql(u8, backup_id, prepared.current_id)) return error.WorkspaceChanged;
    // Re-read all recovery bytes too: a successful scan alone is not durable proof.
    try preflight_blobs(a, ctx, current);
    // Confirmation and preparation are not authority. Denies/asks discovered
    // here return before the journal or ANY workspace mutation (including stage).
    try preflight_mutations(a, ctx, current, target, prepared.stages);
    var receipt = RestoreReceipt{
        .backup = .{ .id = try mem_utils.dupe(alloc, backup_id) },
        .journal_name = undefined,
    };
    errdefer mem_utils.free(alloc, receipt.backup.id);
    receipt.journal_name = try random_name(alloc, "restore-", ".journal");
    errdefer mem_utils.free(alloc, receipt.journal_name);
    const journal = try std.fmt.allocPrint(a, "REIRIN-WORKSPACE-RESTORE-1\ntarget={s}\nbackup={s}\n", .{ prepared.target_id, backup_id });
    try write_exclusive(ctx.storage, receipt.journal_name, journal);
    apply_manifest(a, ctx, current, target, prepared.stages, fail_after) catch |err| {
        return .{ .recovery_required = .{ .receipt = receipt, .cause = err } };
    };
    // The completion marker is separate and immutable. A missing marker means
    // recovery inspection is required, including a crash after the last write.
    const complete = std.fmt.allocPrint(a, "{s}.complete", .{receipt.journal_name}) catch |err|
        return .{ .recovery_required = .{ .receipt = receipt, .cause = err } };
    write_exclusive(ctx.storage, complete, "complete\n") catch |err|
        return .{ .recovery_required = .{ .receipt = receipt, .cause = err } };
    return .{ .restored = receipt };
}

/// Read-only discovery for startup and /tree recover. Validates journal shape,
/// marker contents, backup manifest digest and workspace binding. Backup blobs
/// are verified by prepare_recovery before it returns a confirmation plan.
/// Any corrupt/unsafe journal is an error, never silently treated as completed.
pub fn list_journals(alloc: Allocator, workspace_root: []const u8, storage_root: []const u8, policy: checkpoint_policy.Policy) !JournalList {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer mem_utils.deinit_arena(arena);
    const a = arena.allocator();
    const ctx = try Context.init(a, workspace_root, storage_root, policy);
    defer ctx.deinit();
    var items: std.ArrayList(JournalInfo) = .empty;
    var iter = ctx.storage.iterate();
    var visited: usize = 0;
    while (try iter.next(io_mod.getIo())) |item| {
        visited += 1;
        if (visited > limits.storage_entries) return error.CheckpointLimitExceeded;
        if (!std.mem.startsWith(u8, item.name, "restore-") or !std.mem.endsWith(u8, item.name, ".journal")) continue;
        if (items.items.len >= limits.journals) return error.CheckpointLimitExceeded;
        try items.append(a, try read_journal(a, ctx, item.name));
    }
    sort_utils.sort(JournalInfo, items.items, {}, struct {
        fn less(_: void, left: JournalInfo, right: JournalInfo) bool {
            return std.mem.lessThan(u8, left.journal_name, right.journal_name);
        }
    }.less);
    return .{ .arena = arena, .items = items.items };
}

/// Returns the ordinary confirmation plan for a journal's validated backup.
/// Works for incomplete journals and for on-demand undo of a completed restore.
/// No workspace writes occur here; restore still requires explicit consent.
pub fn prepare_recovery(alloc: Allocator, workspace_root: []const u8, storage_root: []const u8, journal_name: []const u8, policy: checkpoint_policy.Policy) !PreparedRestore {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena);
    const ctx = try Context.init(arena.allocator(), workspace_root, storage_root, policy);
    defer ctx.deinit();
    const journal = try read_journal(arena.allocator(), ctx, journal_name);
    return prepare(alloc, workspace_root, storage_root, journal.backup_id, policy);
}

/// Mark an incomplete journal recovered only after a successful restore OF ITS
/// BACKUP. Caller keeps writers quiescent and holds the coordination lock through
/// restore and this call. The completed recovery journal is independently checked,
/// and the live workspace must still match that backup. No blind acknowledgement.
/// Failure leaves the original journal pending. An existing identical resolution
/// is idempotent; all journals/backups are retained for later inspection or undo.
pub fn resolve_recovery(alloc: Allocator, workspace_root: []const u8, storage_root: []const u8, journal_name: []const u8, recovery_journal_name: []const u8, policy: checkpoint_policy.Policy) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena);
    const a = arena.allocator();
    const ctx = try Context.init(a, workspace_root, storage_root, policy);
    defer ctx.deinit();
    const original = try read_journal(a, ctx, journal_name);
    if (original.state == .recovered) {
        if (!std.mem.eql(u8, original.recovered_by.?, recovery_journal_name)) return error.RecoveryReceiptMismatch;
        return;
    }
    if (original.state != .incomplete) return error.JournalNotIncomplete;
    const recovery = try read_journal(a, ctx, recovery_journal_name);
    if (recovery.state != .completed or !std.mem.eql(u8, recovery.target_id, original.backup_id)) return error.RecoveryReceiptMismatch;
    const target = try load_manifest(a, ctx, original.backup_id);
    try preflight_blobs(a, ctx, target);
    const current = try scan(a, ctx);
    try protect_exclusions(target, current);
    if ((try changes_between(a, current, target)).len != 0) return error.WorkspaceChanged;
    const name = try std.fmt.allocPrint(a, "{s}.resolved", .{journal_name});
    const bytes = try std.fmt.allocPrint(a, resolved_magic ++ "{s}\n", .{recovery_journal_name});
    try store_immutable(a, ctx.storage, name, bytes);
}

fn validate_journal_name(name: []const u8) !void {
    if (name.len != "restore-".len + 32 + ".journal".len or
        !std.mem.startsWith(u8, name, "restore-") or !std.mem.endsWith(u8, name, ".journal")) return error.InvalidJournalName;
    for (name["restore-".len..][0..32]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidJournalName;
}

fn read_journal_record(a: Allocator, ctx: Context, name: []const u8) !JournalInfo {
    try validate_journal_name(name);
    const bytes = try read_regular(a, ctx.storage, name, 256);
    const prefix = journal_magic ++ "target=";
    const middle = "\nbackup=";
    if (bytes.len != prefix.len + 64 + middle.len + 64 + 1 or
        !std.mem.startsWith(u8, bytes, prefix) or bytes[bytes.len - 1] != '\n') return error.CorruptJournal;
    const target = bytes[prefix.len..][0..64];
    if (!std.mem.eql(u8, bytes[prefix.len + 64 ..][0..middle.len], middle)) return error.CorruptJournal;
    const backup = bytes[prefix.len + 64 + middle.len ..][0..64];
    validate_id(target) catch return error.CorruptJournal;
    validate_id(backup) catch return error.CorruptJournal;
    const owned_name = try mem_utils.dupe(a, name);
    // Listing owns just identifiers, not every full backup manifest.
    var validation = std.heap.ArenaAllocator.init(a);
    defer mem_utils.deinit_arena(validation);
    _ = try load_manifest(validation.allocator(), ctx, backup);
    return .{ .journal_name = owned_name, .target_id = target, .backup_id = backup };
}

fn journal_completed(a: Allocator, ctx: Context, name: []const u8) !bool {
    const marker = try std.fmt.allocPrint(a, "{s}.complete", .{name});
    const bytes = read_regular(a, ctx.storage, marker, 64) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (!std.mem.eql(u8, bytes, "complete\n")) return error.CorruptJournal;
    return true;
}

fn read_journal(a: Allocator, ctx: Context, name: []const u8) !JournalInfo {
    var info = try read_journal_record(a, ctx, name);
    const complete = try journal_completed(a, ctx, name);
    const marker = try std.fmt.allocPrint(a, "{s}.resolved", .{name});
    const resolved = read_regular(a, ctx.storage, marker, 256) catch |err| switch (err) {
        error.FileNotFound => {
            info.state = if (complete) .completed else .incomplete;
            return info;
        },
        else => return err,
    };
    if (complete or !std.mem.startsWith(u8, resolved, resolved_magic) or
        resolved.len <= resolved_magic.len or resolved[resolved.len - 1] != '\n') return error.CorruptJournal;
    const recovery_name = resolved[resolved_magic.len .. resolved.len - 1];
    if (std.mem.eql(u8, recovery_name, name)) return error.CorruptJournal;
    const recovery = try read_journal_record(a, ctx, recovery_name);
    if (!try journal_completed(a, ctx, recovery_name) or !std.mem.eql(u8, recovery.target_id, info.backup_id)) return error.CorruptJournal;
    info.state = .recovered;
    info.recovered_by = recovery.journal_name;
    return info;
}

fn validate_absolute(path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path) or path.len > limits.path_bytes) return error.InvalidRoot;
    if (path.len > 1 and path[path.len - 1] == '/') return error.InvalidRoot;
    if (path.len > 1) try validate_relative(path[1..]);
}

fn validate_relative(path: []const u8) !void {
    if (path.len == 0 or path.len > limits.path_bytes or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
        count += 1;
        if (count > limits.depth) return error.CheckpointLimitExceeded;
    }
}

fn inside(parent: []const u8, child: []const u8) bool {
    return std.mem.eql(u8, parent, child) or (std.mem.startsWith(u8, child, parent) and
        (std.mem.eql(u8, parent, "/") or (child.len > parent.len and child[parent.len] == '/')));
}

fn relative_to(root: []const u8, path: []const u8) []const u8 {
    return path[root.len + @as(usize, if (std.mem.eql(u8, root, "/")) 0 else 1) ..];
}

fn binary_search_string(sorted: []const []const u8, target: []const u8) bool {
    var low: usize = 0;
    var high = sorted.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, sorted[mid], target)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return true,
        }
    }
    return false;
}

/// Path-component order where '/' sorts before all other characters so that
/// after prefix pruning, any ancestor prefix of `path` is always the unique
/// predecessor of `path` in a sorted slice.
fn path_order(a: []const u8, b: []const u8) std.math.Order {
    const min_len = @min(a.len, b.len);
    for (a[0..min_len], b[0..min_len]) |ca, cb| {
        if (ca == cb) continue;
        if (ca == '/') return .lt;
        if (cb == '/') return .gt;
        return std.math.order(ca, cb);
    }
    return std.math.order(a.len, b.len);
}

fn path_less(_: void, a: []const u8, b: []const u8) bool {
    return path_order(a, b) == .lt;
}

/// Sorted, prefix-pruned exclusion index supporting O(log E) prefix queries
/// plus a small dynamic list for exclusions discovered mid-traversal.
const ExclusionIndex = struct {
    sorted: []const []const u8 = &.{},
    dynamic: std.ArrayList([]const u8) = .empty,

    fn init(a: Allocator, items: []const []const u8) !ExclusionIndex {
        if (items.len == 0) return .{};
        const copy = try a.alloc([]const u8, items.len);
        @memcpy(copy, items);
        sort_utils.sort([]const u8, copy, {}, path_less);
        var kept: usize = 0;
        for (copy) |path| {
            if (kept > 0 and inside(copy[kept - 1], path)) continue;
            copy[kept] = path;
            kept += 1;
        }
        return .{ .sorted = copy[0..kept] };
    }

    fn add_dynamic(self: *ExclusionIndex, a: Allocator, path: []const u8) !void {
        if (self.contains(path)) return;
        try self.dynamic.append(a, path);
    }

    fn contains(self: *const ExclusionIndex, path: []const u8) bool {
        if (self.sorted.len > 0) {
            var low: usize = 0;
            var high = self.sorted.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                switch (path_order(self.sorted[mid], path)) {
                    .lt => low = mid + 1,
                    .gt => high = mid,
                    .eq => return true,
                }
            }
            if (low > 0 and inside(self.sorted[low - 1], path)) return true;
        }
        for (self.dynamic.items) |prefix| {
            if (inside(prefix, path)) return true;
        }
        return false;
    }
};

fn excluded_path(excluded: []const []const u8, path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".git")) return true;
    if (excluded.len == 0) return false;
    var end: usize = 0;
    while (end < path.len) {
        end = std.mem.findScalarPos(u8, path, end, '/') orelse path.len;
        if (binary_search_string(excluded, path[0..end])) return true;
        if (end < path.len) end += 1;
    }
    return false;
}

fn add_exclusion(
    a: Allocator,
    list: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    index: ?*ExclusionIndex,
    ctx: Context,
    absolute: []const u8,
) !void {
    if (inside(absolute, ctx.root)) return error.ExcludedWorkspaceRoot;
    if (!inside(ctx.root, absolute)) return;
    const rel = relative_to(ctx.root, absolute);
    try validate_relative(rel);
    if (seen.contains(rel)) return;
    if (list.items.len >= limits.entries) return error.CheckpointLimitExceeded;
    const duped = try mem_utils.dupe(a, rel);
    try list.append(a, duped);
    try seen.put(a, duped, {});
    if (index) |idx| try idx.add_dynamic(a, duped);
}

// Windows permissions are attributes, not POSIX modes; Context.init already
// rejects every platform other than Linux and macOS.
fn mode_bits(permissions: std.Io.File.Permissions) !u32 {
    if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
    return @intCast(permissions.toMode());
}

fn permissions_from_mode(bits: u32) !std.Io.File.Permissions {
    if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
    return .fromMode(@intCast(bits));
}

fn mode(stat: std.Io.File.Stat) !u32 {
    const bits = try mode_bits(stat.permissions);
    if (bits & 0o7000 != 0) return error.UnsupportedMode;
    return @intCast(bits & 0o777);
}

fn scan(a: Allocator, ctx: Context) !Manifest {
    return scan_internal(a, ctx, null, null, null, null);
}

fn scan_internal(
    a: Allocator,
    ctx: Context,
    prior_cache: ?*const ScanCache,
    next_cache: ?*std.StringHashMapUnmanaged(CachedFile),
    captured_at_ns_out: ?*i96,
    stats: ?*ScanStats,
) !Manifest {
    var excluded: std.ArrayList([]const u8) = .empty;
    var excluded_seen: std.StringHashMapUnmanaged(void) = .empty;
    try add_exclusion(a, &excluded, &excluded_seen, null, ctx, ctx.store);
    if (io_mod.getenv("HOME")) |home| {
        if (!std.fs.path.isAbsolute(home)) return error.InvalidProfileRoot;
        // Settings resolves HOME before opening .reirin without following that
        // final component. Match its actual location when HOME is an alias.
        // This resolves only the exclusion identity, never captures its data.
        const actual_home = io_mod.realpathAlloc(a, home) catch |err| switch (err) {
            error.FileNotFound => try std.fs.path.resolve(a, &.{home}),
            else => return err,
        };
        const profile = try std.fs.path.join(a, &.{ actual_home, ".reirin" });
        try add_exclusion(a, &excluded, &excluded_seen, null, ctx, profile);
    }
    // Build output, caches and dependencies are regenerable and often huge.
    // Git decides inside a work tree; otherwise the workspace's own .gitignore
    // and .ignore files do.
    const ignored = try workspace_files.gitIgnoredPaths(a, ctx.root) orelse try ignore_file_paths(a, ctx, excluded.items);
    for (ignored) |path| {
        try validate_relative(path);
        if (!excluded_seen.contains(path)) {
            try excluded.append(a, path);
            try excluded_seen.put(a, path, {});
        }
    }
    // Discover administrative redirects before reading file bodies. A .git file
    // can point at an otherwise ordinary-looking directory earlier in sort order.
    var discover_index = try ExclusionIndex.init(a, excluded.items);
    var visited: usize = 0;
    _ = try discover(a, ctx, ctx.workspace, "", &excluded, &excluded_seen, &discover_index, &visited, 0);
    sort_unique(&excluded);
    const scan_index = try ExclusionIndex.init(a, excluded.items);
    const scan_started_ns = fs_clock_now_ns();
    if (captured_at_ns_out) |out| out.* = scan_started_ns;
    var entries: std.ArrayList(Entry) = .empty;
    var total: u64 = 0;
    var linked: std.ArrayList([]const u8) = .empty;
    try scan_dir(
        a,
        ctx,
        ctx.workspace,
        ctx.mount_identity,
        "",
        &scan_index,
        prior_cache,
        next_cache,
        scan_started_ns,
        stats,
        &entries,
        &linked,
        &total,
        0,
    );
    // Hard-linked files share bytes with paths outside the manifest (package
    // manager stores); restoring one would silently split that identity, so
    // they are recorded as protected exclusions instead of captured.
    if (excluded.items.len + linked.items.len > limits.entries) return error.CheckpointLimitExceeded;
    try excluded.appendSlice(a, linked.items);
    sort_unique(&excluded);
    sort_utils.sort(Entry, entries.items, {}, entry_less);
    try check_live_root(ctx);
    return .{ .workspace_root = ctx.root, .device = ctx.device, .inode = ctx.inode, .root_mode = try mode(try ctx.workspace.stat(io_mod.getIo())), .excluded = excluded.items, .entries = entries.items };
}

fn ignore_file_paths(a: Allocator, ctx: Context, skip: []const []const u8) ![]const []const u8 {
    const check: ignore_files.Check = .{ .context = &ctx, .require_read = struct {
        fn require_read(context: *const anyopaque, relative: []const u8) anyerror!void {
            const self: *const Context = @ptrCast(@alignCast(context));
            try self.require_read(if (std.mem.eql(u8, relative, ".")) "" else relative);
        }
    }.require_read };
    return ignore_files.ignoredPaths(a, ctx.workspace, .{
        .max_depth = limits.depth,
        .max_entries = limits.discovery_entries,
        .skip = skip,
        .check = check,
    });
}

fn join_relative(a: Allocator, prefix: []const u8, leaf: []const u8) ![]const u8 {
    const path = if (prefix.len == 0) try mem_utils.dupe(a, leaf) else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, leaf });
    try validate_relative(path);
    return path;
}

const Size = struct {
    entries: u64 = 0,
    bytes: u64 = 0,

    fn add(self: *Size, other: Size) void {
        self.entries +|= other.entries;
        self.bytes +|= other.bytes;
    }

    fn oversized(self: Size) bool {
        return self.entries > limits.dir_entries or self.bytes > limits.dir_bytes;
    }
};

const SizedDir = struct {
    path: []const u8,
    size: Size,

    fn larger(_: void, left: SizedDir, right: SizedDir) bool {
        return left.size.bytes > right.size.bytes or
            (left.size.bytes == right.size.bytes and left.size.entries > right.size.entries);
    }
};

/// Excludes Git administrative entries, files too large to capture, and
/// oversized directories, returning the retained size of `dir`. At the root,
/// the largest remaining directories are excluded until the capture bounds fit.
fn discover(
    a: Allocator,
    ctx: Context,
    dir: std.Io.Dir,
    prefix: []const u8,
    excluded: *std.ArrayList([]const u8),
    excluded_seen: *std.StringHashMapUnmanaged(void),
    exclusion_index: *ExclusionIndex,
    visited: *usize,
    depth: usize,
) anyerror!Size {
    if (depth > limits.depth) return error.CheckpointLimitExceeded;
    if (depth == 0) try ctx.require_read_entry(".");
    var size: Size = .{};
    var children: std.ArrayList(SizedDir) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io_mod.getIo())) |item| {
        visited.* += 1;
        if (visited.* > limits.discovery_entries) return error.CheckpointLimitExceeded;
        const path = try join_relative(a, prefix, item.name);
        // Excluded private/runtime trees are never inspected as workspace data.
        if (exclusion_index.contains(path)) continue;
        try ctx.require_read_entry(path);
        if (!std.mem.eql(u8, item.name, ".git") and std.ascii.eqlIgnoreCase(item.name, ".git")) {
            try ctx.require_read_entry(try join_relative(a, prefix, ".git"));
        }
        if (try is_git_entry(dir, item.name)) {
            const absolute = try std.fs.path.join(a, &.{ ctx.root, path });
            try add_exclusion(a, excluded, excluded_seen, exclusion_index, ctx, absolute);
            const stat = try dir.statFile(io_mod.getIo(), item.name, .{ .follow_symlinks = false });
            if (stat.kind == .file) {
                const bytes = try read_regular(a, dir, item.name, 64 * 1024);
                defer mem_utils.free(a, bytes);
                const text = std.mem.trim(u8, bytes, " \t\r\n");
                if (!std.mem.startsWith(u8, text, "gitdir: ")) return error.InvalidGitAdministrativeEntry;
                try git_redirect(a, ctx, prefix, text[8..], excluded, excluded_seen, exclusion_index);
            } else if (stat.kind == .sym_link) {
                var buffer: [limits.path_bytes]u8 = undefined;
                const n = try dir.readLink(io_mod.getIo(), item.name, &buffer);
                try git_redirect(a, ctx, prefix, buffer[0..n], excluded, excluded_seen, exclusion_index);
            } else if (stat.kind != .directory) return error.InvalidGitAdministrativeEntry;
            continue;
        }
        const stat = try dir.statFile(io_mod.getIo(), item.name, .{ .follow_symlinks = false });
        switch (stat.kind) {
            .directory => {
                const child = try dir.openDir(io_mod.getIo(), item.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io_mod.getIo());
                try check_mount_fd(ctx, child.handle);
                var child_size = try discover(a, ctx, child, path, excluded, excluded_seen, exclusion_index, visited, depth + 1);
                child_size.entries +|= 1;
                if (child_size.oversized()) {
                    try exclude_relative(a, excluded, excluded_seen, exclusion_index, ctx, path);
                } else {
                    size.add(child_size);
                    if (depth == 0) try children.append(a, .{ .path = path, .size = child_size });
                }
            },
            // Hard-linked files are excluded by scan_dir and never captured.
            .file => if (stat.size > limits.file_bytes) {
                try exclude_relative(a, excluded, excluded_seen, exclusion_index, ctx, path);
            } else size.add(.{ .entries = 1, .bytes = if (stat.nlink != 1) 0 else stat.size }),
            else => size.add(.{ .entries = 1 }),
        }
    }
    if (depth == 0) {
        sort_utils.sort(SizedDir, children.items, {}, SizedDir.larger);
        for (children.items) |child| {
            if (size.entries <= limits.entries and size.bytes <= limits.total_bytes) break;
            try exclude_relative(a, excluded, excluded_seen, exclusion_index, ctx, child.path);
            size.entries -= child.size.entries;
            size.bytes -= child.size.bytes;
        }
    }
    return size;
}

fn exclude_relative(
    a: Allocator,
    excluded: *std.ArrayList([]const u8),
    excluded_seen: *std.StringHashMapUnmanaged(void),
    exclusion_index: *ExclusionIndex,
    ctx: Context,
    relative: []const u8,
) !void {
    try add_exclusion(a, excluded, excluded_seen, exclusion_index, ctx, try std.fs.path.join(a, &.{ ctx.root, relative }));
}

/// Manifests require strictly increasing exclusions; sources may overlap.
fn sort_unique(list: *std.ArrayList([]const u8)) void {
    sort_utils.sort([]const u8, list.items, {}, string_less);
    var kept: usize = 0;
    for (list.items) |path| {
        if (kept > 0 and std.mem.eql(u8, list.items[kept - 1], path)) continue;
        list.items[kept] = path;
        kept += 1;
    }
    list.shrinkRetainingCapacity(kept);
}

fn path_in_git(absolute: []const u8) !bool {
    var start: usize = 1;
    var parts = std.mem.splitScalar(u8, absolute[1..], '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".git")) return true;
        if (std.ascii.eqlIgnoreCase(part, ".git")) {
            const parent_path = absolute[0..if (start == 1) 1 else start - 1];
            const parent = try io_mod.openDirAbsoluteNoFollow(parent_path, .{});
            defer parent.close(io_mod.getIo());
            if (try is_git_entry(parent, part)) return true;
        }
        start += part.len + 1;
    }
    return false;
}

fn is_git_entry(dir: std.Io.Dir, name: []const u8) !bool {
    if (std.mem.eql(u8, name, ".git")) return true;
    if (!std.ascii.eqlIgnoreCase(name, ".git")) return false;
    // On a case-insensitive filesystem .GIT may be the administrative entry
    // reached by Git as .git. Do not exclude a distinct .GIT on case-sensitive
    // filesystems merely because its spelling resembles an administrative name.
    const git = dir.statFile(io_mod.getIo(), ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const entry = try dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
    return git.inode == entry.inode and git.kind == entry.kind;
}

fn git_redirect(
    a: Allocator,
    ctx: Context,
    prefix: []const u8,
    target: []const u8,
    excluded: *std.ArrayList([]const u8),
    excluded_seen: *std.StringHashMapUnmanaged(void),
    exclusion_index: *ExclusionIndex,
) !void {
    if (target.len == 0 or std.mem.findScalar(u8, target, 0) != null) return error.InvalidGitAdministrativeEntry;
    const base = try std.fs.path.join(a, &.{ ctx.root, prefix });
    const absolute = try std.fs.path.resolve(a, &.{ base, target });
    try add_exclusion(a, excluded, excluded_seen, exclusion_index, ctx, absolute);
    // Never inspect outside the workspace, even for Git metadata.
    if (!inside(ctx.root, absolute)) return;
    const admin_relative = relative_to(ctx.root, absolute);
    try ctx.require_read(admin_relative);
    const admin = try io_mod.openDirAbsoluteNoFollow(absolute, .{ .iterate = true });
    defer admin.close(io_mod.getIo());
    try check_mount_fd(ctx, admin.handle);
    try ctx.require_read(try join_relative(a, admin_relative, "commondir"));
    const common = read_regular(a, admin, "commondir", limits.path_bytes) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer mem_utils.free(a, common);
    const common_path = try std.fs.path.resolve(a, &.{ absolute, std.mem.trim(u8, common, "\r\n") });
    try add_exclusion(a, excluded, excluded_seen, exclusion_index, ctx, common_path);
}

fn scan_dir(
    a: Allocator,
    ctx: Context,
    dir: std.Io.Dir,
    parent_mount: MountIdentity,
    prefix: []const u8,
    exclusion_index: *const ExclusionIndex,
    prior_cache: ?*const ScanCache,
    next_cache: ?*std.StringHashMapUnmanaged(CachedFile),
    scan_started_ns: i96,
    stats: ?*ScanStats,
    entries: *std.ArrayList(Entry),
    linked: *std.ArrayList([]const u8),
    total: *u64,
    depth: usize,
) anyerror!void {
    if (depth > limits.depth) return error.CheckpointLimitExceeded;
    if (depth == 0) try ctx.require_read_entry(".");
    var iter = dir.iterate();
    while (try iter.next(io_mod.getIo())) |item| {
        const path = try join_relative(a, prefix, item.name);
        if (std.mem.eql(u8, item.name, ".git") or exclusion_index.contains(path)) continue;
        if (entries.items.len >= limits.entries) return error.CheckpointLimitExceeded;
        try ctx.require_read_entry(path);
        const stat = try stat_entry_on_mount(ctx, dir, parent_mount, item.name);
        var entry = Entry{ .path = path, .kind = undefined };
        switch (stat.kind) {
            .directory => {
                entry.kind = .directory;
                entry.mode = try mode(stat);
                const child = try dir.openDir(io_mod.getIo(), item.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io_mod.getIo());
                try check_mount_fd(ctx, child.handle);
                if ((try child.stat(io_mod.getIo())).inode != stat.inode) return error.WorkspaceChanged;
                try entries.append(a, entry);
                try scan_dir(
                    a,
                    ctx,
                    child,
                    ctx.mount_identity,
                    path,
                    exclusion_index,
                    prior_cache,
                    next_cache,
                    scan_started_ns,
                    stats,
                    entries,
                    linked,
                    total,
                    depth + 1,
                );
                continue;
            },
            .file => {
                if (stat.nlink != 1) {
                    try linked.append(a, path);
                    continue;
                }
                if (stat.size > limits.file_bytes or total.* + stat.size > limits.total_bytes) return error.CheckpointLimitExceeded;
                entry.kind = .file;
                entry.mode = try mode(stat);
                var cache_hit = false;
                if (prior_cache) |pc| {
                    if (pc.entries.get(path)) |cached| {
                        if (cached.inode == stat.inode and
                            cached.size == stat.size and
                            cached.mtime.nanoseconds == stat.mtime.nanoseconds and
                            cached.ctime.nanoseconds == stat.ctime.nanoseconds and
                            cached.mode == entry.mode and
                            !is_racily_clean(stat, pc.captured_at_ns, scan_started_ns))
                        {
                            var blob_name_buf: [80]u8 = undefined;
                            const blob_name = try std.fmt.bufPrint(&blob_name_buf, "blob-{s}", .{std.fmt.bytesToHex(cached.digest, .lower)});
                            if (try existing_blob_on_mount(ctx.storage, ctx.storage_mount_identity, blob_name, @intCast(stat.size)) == .stored) {
                                total.* += stat.size;
                                entry.size = stat.size;
                                entry.digest = cached.digest;
                                cache_hit = true;
                                if (stats) |s| s.cache_hits += 1;
                            }
                        }
                    }
                }
                if (!cache_hit) {
                    if (stats) |s| {
                        s.cache_misses += 1;
                        s.regular_file_reads += 1;
                    }
                    const bytes = try read_regular_known(a, dir, parent_mount, item.name, stat, limits.file_bytes);
                    defer mem_utils.free(a, bytes);
                    if (bytes.len != stat.size) return error.WorkspaceChanged;
                    total.* += bytes.len;
                    entry.size = bytes.len;
                    entry.digest = hash(bytes);
                    try store_blob_on_mount(a, ctx.storage, ctx.storage_mount_identity, entry.digest, bytes);
                    const after = try stat_entry_on_mount(ctx, dir, parent_mount, item.name);
                    if (!same_stat(stat, after)) return error.WorkspaceChanged;
                }
                if (next_cache) |nc| {
                    try nc.put(a, path, .{
                        .inode = stat.inode,
                        .size = entry.size,
                        .mtime = stat.mtime,
                        .ctime = stat.ctime,
                        .mode = entry.mode,
                        .digest = entry.digest,
                    });
                }
                try entries.append(a, entry);
                continue;
            },
            .sym_link => {
                entry.kind = .symlink;
                var buffer: [limits.path_bytes]u8 = undefined;
                const n = try dir.readLink(io_mod.getIo(), item.name, &buffer);
                if (n == buffer.len) return error.CheckpointLimitExceeded;
                entry.link = try mem_utils.dupe(a, buffer[0..n]);
            },
            else => return error.UnsupportedEntry,
        }
        const after = try stat_entry_on_mount(ctx, dir, parent_mount, item.name);
        if (!same_stat(stat, after)) return error.WorkspaceChanged;
        try entries.append(a, entry);
    }
}

fn same_stat(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.inode == b.inode and a.kind == b.kind and a.size == b.size and
        a.nlink == b.nlink and a.permissions == b.permissions and
        a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn read_regular(a: Allocator, dir: std.Io.Dir, name: []const u8, bound: usize) ![]u8 {
    const parent_mount = try mount_identity_fd(dir.handle);
    try check_entry_mount_with_parent(dir, parent_mount, name);
    const initial = try dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
    return read_regular_known(a, dir, parent_mount, name, initial, bound);
}

fn read_regular_known(
    a: Allocator,
    dir: std.Io.Dir,
    parent_mount: MountIdentity,
    name: []const u8,
    initial: std.Io.File.Stat,
    bound: usize,
) ![]u8 {
    if (initial.kind != .file or initial.nlink != 1) return error.UnsafeFile;
    if (initial.size > bound) return error.CheckpointLimitExceeded;
    var file = try io_mod.openFileNoFollow(dir, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io_mod.getIo());
    try require_same_mount(parent_mount, try mount_identity_fd(file.handle));
    if (!same_stat(initial, try file.stat(io_mod.getIo()))) return error.WorkspaceChanged;
    const bytes = try io_mod.readFileToEnd(a, &file, bound + 1);
    errdefer mem_utils.free(a, bytes);
    if (bytes.len > bound) return error.CheckpointLimitExceeded;
    if (bytes.len != initial.size or !same_stat(initial, try file.stat(io_mod.getIo()))) return error.WorkspaceChanged;
    return bytes;
}

fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn validate_id(id: []const u8) !void {
    if (id.len != 64) return error.InvalidCheckpointId;
    for (id) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidCheckpointId;
}

fn artifact_name(a: Allocator, prefix: []const u8, digest: Digest) ![]u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ prefix, std.fmt.bytesToHex(digest, .lower) });
}

fn random_name(a: Allocator, prefix: []const u8, suffix: []const u8) ![]u8 {
    var bytes: [16]u8 = undefined;
    io_mod.getIo().random(&bytes);
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ prefix, std.fmt.bytesToHex(bytes, .lower), suffix });
}

fn write_exclusive(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    try publish_synced(dir, name, bytes);
    // If this sync fails, keep the complete final. Retrying verifies and syncs
    // it; deleting it here could invalidate another reader's durable reference.
    try io_mod.syncVerifiedDir(dir);
}

/// Publishes fully synced bytes under name without syncing the directory
/// entry. The caller must sync dir before anything durable references name.
fn publish_synced(dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    io_mod.e2eFailIfDurableMutationAttempted();
    var random: [16]u8 = undefined;
    io_mod.getIo().random(&random);
    var name_buffer: [64]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&name_buffer, ".checkpoint-publish-{s}", .{std.fmt.bytesToHex(random, .lower)});
    var file = try dir.createFile(io_mod.getIo(), temporary, .{ .exclusive = true, .permissions = private_file });
    defer file.close(io_mod.getIo());
    var published = false;
    defer if (!published) dir.deleteFile(io_mod.getIo(), temporary) catch {};
    try file.writeStreamingAll(io_mod.getIo(), bytes);
    try io_mod.syncFile(file);
    // A killed writer can leave only an unreferenced temporary or a complete
    // synced final. Never overwrite an existing digest, and never hard-link it:
    // a crash must not leave a final artifact with nlink == 2.
    try publish_no_clobber(dir, temporary, name);
    published = true;
}

/// The source must be a fresh .checkpoint-publish-* inode with a name distinct
/// from the final artifact. Darwin permits same-file RENAME_EXCL to succeed on
/// case-insensitive filesystems; self-renames are not artifact publication.
///
/// Atomic rename that fails with PathAlreadyExists instead of replacing. Zig's
/// portable renamePreserve hard-links on Darwin (crash leaves nlink == 2) and
/// treats an unsupported-flag EINVAL as a programmer bug, so call the kernel
/// primitives directly and fail closed with OperationUnsupported.
fn publish_no_clobber(dir: std.Io.Dir, from: []const u8, to: []const u8) !void {
    var from_buffer: [limits.path_bytes + 1]u8 = undefined;
    var to_buffer: [limits.path_bytes + 1]u8 = undefined;
    const from_z = try std.fmt.bufPrintZ(&from_buffer, "{s}", .{from});
    const to_z = try std.fmt.bufPrintZ(&to_buffer, "{s}", .{to});
    while (true) {
        const err = switch (builtin.os.tag) {
            .linux => std.os.linux.errno(std.os.linux.renameat2(dir.handle, from_z, dir.handle, to_z, .{ .NOREPLACE = true })),
            .macos => std.posix.errno(darwin_rename.renameatx_np(dir.handle, from_z, dir.handle, to_z, darwin_rename.RENAME_EXCL)),
            else => return error.OperationUnsupported,
        };
        switch (err) {
            .SUCCESS => return,
            .INTR => continue,
            .EXIST, .NOTEMPTY => return error.PathAlreadyExists,
            .INVAL, .OPNOTSUPP, .NOSYS => return error.OperationUnsupported,
            .NOENT => return error.FileNotFound,
            .NOSPC, .DQUOT => return error.NoSpaceLeft,
            .ACCES, .PERM => return error.AccessDenied,
            else => return error.CheckpointPublicationFailed,
        }
    }
}

const darwin_rename = struct {
    const RENAME_EXCL: c_uint = 0x4;
    extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
};

/// Publishes or reuses a blob WITHOUT syncing the storage directory; that sync
/// is owed by save_manifest before any manifest can reference the blob.
/// An existing private regular file of the right size is accepted unread: the
/// name is the SHA-256 of the bytes, publishers sync bytes before the no-clobber
/// rename, and blob_bytes verifies size and digest before restore/prepare use
/// it. A same-size corruption therefore fails restore preflight, before any
/// workspace mutation, rather than capture.
fn store_blob_on_mount(a: Allocator, dir: std.Io.Dir, storage_mount: MountIdentity, digest: Digest, bytes: []const u8) !void {
    const name = try artifact_name(a, "blob-", digest);
    defer mem_utils.free(a, name);
    switch (try existing_blob_on_mount(dir, storage_mount, name, bytes.len)) {
        .stored => return,
        .unverified => return verify_existing(a, dir, name, bytes),
        .absent => {},
    }
    publish_synced(dir, name, bytes) catch |err| switch (err) {
        // A concurrent or killed writer published the same digest first.
        error.PathAlreadyExists => switch (try existing_blob_on_mount(dir, storage_mount, name, bytes.len)) {
            .stored => {},
            .unverified => try verify_existing(a, dir, name, bytes),
            .absent => return error.WorkspaceChanged,
        },
        else => return err,
    };
}

const BlobState = enum { absent, stored, unverified };

fn existing_blob_on_mount(dir: std.Io.Dir, storage_mount: MountIdentity, name: []const u8, len: usize) !BlobState {
    if (comptime builtin.os.tag == .linux) {
        if (name.len > limits.path_bytes) return error.InvalidPath;
        var name_buffer: [limits.path_bytes + 1]u8 = undefined;
        @memcpy(name_buffer[0..name.len], name);
        name_buffer[name.len] = 0;
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        var mask = linux.STATX.BASIC_STATS;
        mask.MNT_ID = true;
        mask.MNT_ID_UNIQUE = true;
        while (true) {
            switch (linux.errno(linux.statx(dir.handle, name_buffer[0..name.len :0], linux.AT.SYMLINK_NOFOLLOW, mask, &stx))) {
                .SUCCESS => break,
                .INTR => continue,
                .NOENT => return .absent,
                .LOOP => return error.SymLinkLoop,
                .ACCES => return error.AccessDenied,
                .NOSYS, .INVAL, .OPNOTSUPP => return error.MountIdentityUnavailable,
                else => return error.MountIdentityFailed,
            }
        }
        if (!stx.mask.MNT_ID and !stx.mask.MNT_ID_UNIQUE) return error.MountIdentityUnavailable;
        if (linux_statx_kind(stx.mode) != .file or stx.nlink != 1) return error.UnsafeFile;
        if (stx.size != len) return error.CorruptCheckpoint;
        try require_same_mount(storage_mount, hash(std.mem.asBytes(&stx.mnt_id)));
        // Not written by publish_synced (private_file); fall back to a full check.
        if (stx.mode & 0o077 != 0) return .unverified;
        return .stored;
    }
    const stat = dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.UnsafeFile;
    if (stat.size != len) return error.CorruptCheckpoint;
    try check_entry_mount_with_parent(dir, storage_mount, name);
    // Not written by publish_synced (private_file); fall back to a full check.
    if (try mode_bits(stat.permissions) & 0o077 != 0) return .unverified;
    return .stored;
}

/// Compares an existing artifact with bytes and syncs its data. The caller
/// owns syncing its directory entry.
fn verify_existing(a: Allocator, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const existing = try read_regular(a, dir, name, bytes.len);
    defer mem_utils.free(a, existing);
    if (!std.mem.eql(u8, existing, bytes)) return error.CorruptCheckpoint;
    // A prior writer may have left an unsynced artifact: establish our
    // durability before publishing a reference to it.
    const file = try dir.openFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
    defer file.close(io_mod.getIo());
    try io_mod.syncFile(file);
}

fn store_immutable(a: Allocator, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    write_exclusive(dir, name, bytes) catch |err| switch (err) {
        error.PathAlreadyExists => {
            try verify_existing(a, dir, name, bytes);
            try io_mod.syncVerifiedDir(dir);
        },
        else => return err,
    };
}

fn encode_manifest(a: Allocator, manifest: Manifest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer mem_utils.deinitWriter(&out);
    const w = &out.writer;
    try w.writeAll(magic);
    try write_string(w, manifest.workspace_root);
    try w.writeInt(u64, manifest.device, .little);
    try w.writeInt(u64, manifest.inode, .little);
    try w.writeInt(u32, manifest.root_mode, .little);
    try w.writeInt(u32, @intCast(manifest.excluded.len), .little);
    for (manifest.excluded) |path| try write_string(w, path);
    try w.writeInt(u32, @intCast(manifest.entries.len), .little);
    for (manifest.entries) |entry| {
        try write_string(w, entry.path);
        try w.writeByte(@intFromEnum(entry.kind));
        try w.writeInt(u32, entry.mode, .little);
        switch (entry.kind) {
            .directory => {},
            .file => {
                try w.writeInt(u64, entry.size, .little);
                try w.writeAll(&entry.digest);
            },
            .symlink => try write_string(w, entry.link),
        }
        if (out.written().len > limits.manifest_bytes) return error.CheckpointLimitExceeded;
    }
    if (out.written().len > limits.manifest_bytes) return error.CheckpointLimitExceeded;
    return out.toOwnedSlice();
}

fn write_string(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeInt(u32, @intCast(text.len), .little);
    try w.writeAll(text);
}

fn save_manifest(a: Allocator, dir: std.Io.Dir, manifest: Manifest) ![]const u8 {
    const bytes = try encode_manifest(a, manifest);
    defer mem_utils.free(a, bytes);
    const digest = hash(bytes);
    const name = try artifact_name(a, "manifest-", digest);
    defer mem_utils.free(a, name);
    // The one directory sync owed by store_blob: makes every referenced blob
    // entry durable, including names found already present whose publisher may
    // have been killed before syncing the directory.
    try io_mod.syncVerifiedDir(dir);
    try store_immutable(a, dir, name, bytes);
    return mem_utils.dupe(a, &std.fmt.bytesToHex(digest, .lower));
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,
    fn take(self: *Cursor, len: usize) ![]const u8 {
        if (len > self.bytes.len - self.pos) return error.CorruptCheckpoint;
        const result = self.bytes[self.pos..][0..len];
        self.pos += len;
        return result;
    }
    fn int(self: *Cursor, comptime T: type) !T {
        const bytes = try self.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }
    fn string(self: *Cursor) ![]const u8 {
        const len = try self.int(u32);
        if (len > limits.path_bytes) return error.CheckpointLimitExceeded;
        return self.take(len);
    }
};

fn load_manifest(a: Allocator, ctx: Context, id: []const u8) !Manifest {
    try ctx.require_read(".");
    try validate_id(id);
    const name = try std.fmt.allocPrint(a, "manifest-{s}", .{id});
    const bytes = try read_regular(a, ctx.storage, name, limits.manifest_bytes);
    const hex = std.fmt.bytesToHex(hash(bytes), .lower);
    if (!std.mem.eql(u8, &hex, id)) return error.CorruptCheckpoint;
    var c = Cursor{ .bytes = bytes };
    if (!std.mem.eql(u8, try c.take(magic.len), magic)) return error.UnsupportedSchema;
    const root = try c.string();
    const device = try c.int(u64);
    const inode = try c.int(u64);
    const root_mode = try c.int(u32);
    if (!std.mem.eql(u8, root, ctx.root) or device != ctx.device or inode != ctx.inode) return error.WorkspaceRootMismatch;
    if (root_mode > 0o777) return error.CorruptCheckpoint;
    const exclusion_count = try c.int(u32);
    if (exclusion_count > limits.entries) return error.CheckpointLimitExceeded;
    const excluded = try a.alloc([]const u8, exclusion_count);
    for (excluded, 0..) |*path, i| {
        path.* = try c.string();
        try validate_relative(path.*);
        if (i > 0 and !string_less({}, excluded[i - 1], path.*)) return error.CorruptCheckpoint;
    }
    const count = try c.int(u32);
    if (count > limits.entries) return error.CheckpointLimitExceeded;
    const entries = try a.alloc(Entry, count);
    var seen: std.StringHashMap(Kind) = .init(a);
    defer seen.deinit();
    var total: u64 = 0;
    for (entries, 0..) |*entry, i| {
        const path = try c.string();
        try validate_relative(path);
        // The private manifest is read to verify its digest, but no workspace
        // entry data is decoded/projected until this path is permitted.
        try ctx.require_read(path);
        if (excluded_path(excluded, path)) return error.CorruptCheckpoint;
        if (i > 0 and !string_less({}, entries[i - 1].path, path)) return error.CorruptCheckpoint;
        if (std.fs.path.dirname(path)) |parent| {
            if ((seen.get(parent) orelse return error.CorruptCheckpoint) != .directory) return error.CorruptCheckpoint;
        }
        const kind: Kind = switch (try c.int(u8)) {
            0 => .directory,
            1 => .file,
            2 => .symlink,
            else => return error.CorruptCheckpoint,
        };
        entry.* = .{ .path = path, .kind = kind, .mode = try c.int(u32) };
        if (entry.mode > 0o777) return error.CorruptCheckpoint;
        switch (kind) {
            .directory => {},
            .file => {
                entry.size = try c.int(u64);
                if (entry.size > limits.file_bytes or total + entry.size > limits.total_bytes) return error.CheckpointLimitExceeded;
                total += entry.size;
                @memcpy(&entry.digest, try c.take(32));
            },
            .symlink => {
                entry.link = try c.string();
                if (entry.mode != 0 or entry.link.len == 0 or std.mem.findScalar(u8, entry.link, 0) != null) return error.CorruptCheckpoint;
            },
        }
        try seen.put(path, kind);
    }
    if (c.pos != bytes.len) return error.CorruptCheckpoint;
    return .{ .workspace_root = root, .device = device, .inode = inode, .root_mode = root_mode, .excluded = excluded, .entries = entries };
}

fn blob_bytes(a: Allocator, ctx: Context, entry: Entry) ![]u8 {
    try ctx.require_read(entry.path);
    const name = try artifact_name(a, "blob-", entry.digest);
    defer mem_utils.free(a, name);
    const bytes = try read_regular(a, ctx.storage, name, limits.file_bytes);
    errdefer mem_utils.free(a, bytes);
    if (bytes.len != entry.size or !std.mem.eql(u8, &hash(bytes), &entry.digest)) return error.CorruptCheckpoint;
    return bytes;
}

fn preflight_blobs(a: Allocator, ctx: Context, manifest: Manifest) !void {
    for (manifest.entries) |entry| if (entry.kind == .file) {
        const bytes = try blob_bytes(a, ctx, entry);
        mem_utils.free(a, bytes);
    };
}

fn lookup(manifest: Manifest, path: []const u8) ?Entry {
    var low: usize = 0;
    var high = manifest.entries.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, manifest.entries[mid].path, path)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return manifest.entries[mid],
        }
    }
    return null;
}

fn protect_exclusions(target: Manifest, current: Manifest) !void {
    for (target.entries) |entry| if (excluded_path(current.excluded, entry.path)) return error.ProtectedEntry;
    for (current.excluded) |path| {
        var ancestor = std.fs.path.dirname(path);
        while (ancestor) |parent| {
            // Existing ancestors containing excluded descendants must survive.
            if (lookup(current, parent)) |_| {
                const dest = lookup(target, parent) orelse return error.ProtectedDescendant;
                if (dest.kind != .directory) return error.ProtectedDescendant;
            }
            ancestor = std.fs.path.dirname(parent);
        }
    }
    // Historical exclusions are not permission to delete newly ordinary data.
    for (current.entries) |entry| if (excluded_path(target.excluded, entry.path)) return error.ExclusionScopeChanged;
}

fn equal_entry(a: Entry, b: Entry) bool {
    return a.kind == b.kind and a.mode == b.mode and a.size == b.size and
        std.mem.eql(u8, &a.digest, &b.digest) and std.mem.eql(u8, a.link, b.link);
}

fn changes_between(a: Allocator, current: Manifest, target: Manifest) ![]const Change {
    var result: std.ArrayList(Change) = .empty;
    if (current.root_mode != target.root_mode) try result.append(a, .{ .path = ".", .before = .directory, .after = .directory });
    for (current.entries) |entry| {
        const next = lookup(target, entry.path);
        if (next) |n| if (equal_entry(entry, n)) continue;
        try result.append(a, .{ .path = entry.path, .before = entry.kind, .after = if (next) |n| n.kind else null });
    }
    for (target.entries) |entry| if (lookup(current, entry.path) == null) {
        try result.append(a, .{ .path = entry.path, .before = null, .after = entry.kind });
    };
    return result.items;
}

fn needs_stage(current: Manifest, entry: Entry) bool {
    if (entry.kind == .directory) return false;
    if (lookup(current, entry.path)) |old| return !equal_entry(old, entry);
    return true;
}

fn prepare_stages(a: Allocator, current: Manifest, target: Manifest) ![]const Stage {
    var stages: std.ArrayList(Stage) = .empty;
    for (target.entries) |entry| {
        if (!needs_stage(current, entry)) continue;
        const name = try random_name(a, ".reirin-checkpoint-stage-", "");
        const path = try join_relative(a, std.fs.path.dirname(entry.path) orelse "", name);
        try stages.append(a, .{ .target_path = entry.path, .path = path });
    }
    return stages.items;
}

fn preflight_mutations(a: Allocator, ctx: Context, current: Manifest, target: Manifest, stages: []const Stage) !void {
    // Complete policy preflight, not a loop that authorizes after earlier writes.
    for (try changes_between(a, current, target)) |change| try ctx.require_mutation(change.path);
    var index: usize = 0;
    for (target.entries) |entry| {
        if (!needs_stage(current, entry)) continue;
        if (index >= stages.len) return error.InvalidRestorePlan;
        const stage = stages[index];
        index += 1;
        try validate_relative(stage.path);
        if (!std.mem.eql(u8, stage.target_path, entry.path) or
            !std.mem.eql(u8, std.fs.path.dirname(stage.path) orelse "", std.fs.path.dirname(entry.path) orelse "")) return error.InvalidRestorePlan;
        const name = std.fs.path.basename(stage.path);
        const prefix = ".reirin-checkpoint-stage-";
        if (name.len != prefix.len + 32 or !std.mem.startsWith(u8, name, prefix)) return error.InvalidRestorePlan;
        for (name[prefix.len..]) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidRestorePlan;
        try ctx.require_mutation(stage.path);
    }
    if (index != stages.len) return error.InvalidRestorePlan;
}

const Parent = struct {
    dir: std.Io.Dir,
    leaf: []const u8,
    fn deinit(self: Parent) void {
        self.dir.close(io_mod.getIo());
    }
};

fn open_parent(ctx: Context, path: []const u8) !Parent {
    try validate_relative(path);
    try ctx.require_read(path);
    try check_live_root(ctx);
    var dir = try ctx.workspace.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io_mod.getIo());
    var parts = std.mem.splitScalar(u8, path, '/');
    var part = parts.next().?;
    while (parts.next()) |next| {
        const child = try dir.openDir(io_mod.getIo(), part, .{ .iterate = true, .follow_symlinks = false });
        dir.close(io_mod.getIo());
        dir = child;
        try check_mount_fd(ctx, dir.handle);
        part = next;
    }
    return .{ .dir = dir, .leaf = part };
}

fn check_entry(a: Allocator, ctx: Context, parent: Parent, expected: Entry) !void {
    try ctx.require_read(expected.path);
    try check_entry_mount(parent.dir, parent.leaf);
    const stat = try parent.dir.statFile(io_mod.getIo(), parent.leaf, .{ .follow_symlinks = false });
    switch (expected.kind) {
        .directory => if (stat.kind != .directory) {
            return error.WorkspaceChanged;
        },
        .file => {
            if (stat.kind != .file or stat.nlink != 1) return error.WorkspaceChanged;
            const bytes = try read_regular(a, parent.dir, parent.leaf, limits.file_bytes);
            defer mem_utils.free(a, bytes);
            if (bytes.len != expected.size or !std.mem.eql(u8, &hash(bytes), &expected.digest)) return error.WorkspaceChanged;
        },
        .symlink => {
            if (stat.kind != .sym_link) return error.WorkspaceChanged;
            var buffer: [limits.path_bytes]u8 = undefined;
            const n = try parent.dir.readLink(io_mod.getIo(), parent.leaf, &buffer);
            if (!std.mem.eql(u8, buffer[0..n], expected.link)) return error.WorkspaceChanged;
        },
    }
    if (expected.kind != .symlink and try mode(stat) != expected.mode) return error.WorkspaceChanged;
}

fn tick(operations: *usize, fail_after: ?usize) !void {
    if (builtin.is_test) if (fail_after) |limit| if (operations.* >= limit) return error.InjectedRestoreFailure;
    operations.* += 1;
}

fn apply_manifest(a: Allocator, ctx: Context, current: Manifest, target: Manifest, stages: []const Stage, fail_after: ?usize) !void {
    var operations: usize = 0;
    // Reverse lexical order removes children before their parents. Never use a
    // recursive deletion: unknown/excluded descendants must prevent removal.
    var index = current.entries.len;
    while (index > 0) {
        index -= 1;
        const old = current.entries[index];
        const next = lookup(target, old.path);
        if (next) |n| {
            if (equal_entry(old, n) or (old.kind == .directory and n.kind == .directory)) continue;
            if (old.kind == .file and n.kind == .file) continue; // staged replacement below
        }
        const parent = try open_parent(ctx, old.path);
        defer parent.deinit();
        try check_entry(a, ctx, parent, old);
        try ctx.require_mutation(old.path);
        try tick(&operations, fail_after);
        if (old.kind == .directory) try parent.dir.deleteDir(io_mod.getIo(), parent.leaf) else try parent.dir.deleteFile(io_mod.getIo(), parent.leaf);
        try io_mod.syncVerifiedDir(parent.dir);
    }
    var stage_index: usize = 0;
    for (target.entries) |entry| {
        const old = lookup(current, entry.path);
        if (old) |o| if (equal_entry(o, entry)) continue;
        const parent = try open_parent(ctx, entry.path);
        defer parent.deinit();
        if (entry.kind == .directory) {
            if (old == null or old.?.kind != .directory) {
                try ctx.require_mutation(entry.path);
                try tick(&operations, fail_after);
                try parent.dir.createDir(io_mod.getIo(), parent.leaf, io_mod.private_dir_permissions);
                try io_mod.syncVerifiedDir(parent.dir);
            }
            continue; // final modes go on after all children exist
        }
        if (old != null and old.?.kind == .file and entry.kind == .file) {
            try check_entry(a, ctx, parent, old.?);
        } else {
            if (parent.dir.statFile(io_mod.getIo(), parent.leaf, .{ .follow_symlinks = false })) |_| {
                return error.WorkspaceChanged;
            } else |err| if (err != error.FileNotFound) return err;
        }
        if (stage_index >= stages.len) return error.InvalidRestorePlan;
        const stage = stages[stage_index];
        stage_index += 1;
        if (!std.mem.eql(u8, stage.target_path, entry.path)) return error.InvalidRestorePlan;
        const stage_name = std.fs.path.basename(stage.path);
        try ctx.require_mutation(stage.path);
        var staged = false;
        defer if (staged) parent.dir.deleteFile(io_mod.getIo(), stage_name) catch {};
        if (entry.kind == .file) {
            const bytes = try blob_bytes(a, ctx, entry);
            defer mem_utils.free(a, bytes);
            var file = try parent.dir.createFile(io_mod.getIo(), stage_name, .{ .exclusive = true, .permissions = private_file });
            defer file.close(io_mod.getIo());
            staged = true;
            try file.writeStreamingAll(io_mod.getIo(), bytes);
            try file.setPermissions(io_mod.getIo(), try permissions_from_mode(entry.mode));
            try io_mod.syncFile(file);
        } else {
            try parent.dir.symLink(io_mod.getIo(), entry.link, stage_name, .{});
            staged = true;
        }
        check_entry_mount(parent.dir, parent.leaf) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        try ctx.require_mutation(entry.path);
        try tick(&operations, fail_after);
        try parent.dir.rename(stage_name, parent.dir, parent.leaf, io_mod.getIo());
        staged = false;
        try io_mod.syncVerifiedDir(parent.dir);
    }
    // Directories may be read-only in the target. Apply modes child-first.
    index = target.entries.len;
    while (index > 0) {
        index -= 1;
        const entry = target.entries[index];
        if (entry.kind != .directory) continue;
        const parent = try open_parent(ctx, entry.path);
        defer parent.deinit();
        const dir = try parent.dir.openDir(io_mod.getIo(), parent.leaf, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io_mod.getIo());
        try check_mount_fd(ctx, dir.handle);
        if (try mode_bits((try dir.stat(io_mod.getIo())).permissions) & 0o777 != entry.mode) {
            try ctx.require_mutation(entry.path);
            try tick(&operations, fail_after);
            try dir.setPermissions(io_mod.getIo(), try permissions_from_mode(entry.mode));
            try io_mod.syncVerifiedDir(dir);
        }
    }
    if (current.root_mode != target.root_mode) {
        try check_live_root(ctx);
        try ctx.require_mutation(".");
        try tick(&operations, fail_after);
        try ctx.workspace.setPermissions(io_mod.getIo(), try permissions_from_mode(target.root_mode));
        try io_mod.syncVerifiedDir(ctx.workspace);
    }
    const observed = try scan(a, ctx);
    if ((try changes_between(a, observed, target)).len != 0) return error.RestoreVerificationFailed;
}

fn string_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
fn entry_less(_: void, a: Entry, b: Entry) bool {
    return string_less({}, a.path, b.path);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store: []u8,
    workspace: std.Io.Dir,

    fn init() !Fixture {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "workspace checkpoints require Linux or macOS mount identity");
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
        try tmp.dir.createDir(std.testing.io, "storage", io_mod.private_dir_permissions);
        const root = try io_mod.dirRealpathAlloc(a, tmp.dir, "workspace");
        errdefer mem_utils.free(a, root);
        const store = try io_mod.dirRealpathAlloc(a, tmp.dir, "storage");
        errdefer mem_utils.free(a, store);
        return .{ .tmp = tmp, .root = root, .store = store, .workspace = try tmp.dir.openDir(std.testing.io, "workspace", .{ .iterate = true }) };
    }
    fn deinit(self: *Fixture) void {
        self.workspace.close(std.testing.io);
        std.testing.allocator.free(self.root);
        std.testing.allocator.free(self.store);
        self.tmp.cleanup();
    }
    fn put(self: Fixture, path: []const u8, bytes: []const u8) !void {
        try self.workspace.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }
    fn expect_bytes(self: Fixture, path: []const u8, bytes: []const u8) !void {
        const actual = try read_regular(std.testing.allocator, self.workspace, path, limits.file_bytes);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualSlices(u8, bytes, actual);
    }
    fn expect_absent(self: Fixture, path: []const u8) !void {
        try std.testing.expectError(error.FileNotFound, self.workspace.statFile(std.testing.io, path, .{ .follow_symlinks = false }));
    }
};

const confirmed = RestoreConsent{ .user_confirmed = true, .writers_quiescent = true };

const test_permissions = @import("../permissions/permissions.zig");
const test_saved_permissions = @import("../permissions/session_permission_state.zig");
const test_allow_engine: test_permissions.PermissionEngine = .{ .mode = .full_access };
const test_empty_session: test_saved_permissions.State = .{};

/// Explicit full-access policy for tests that are not about permissions.
fn allow_all(root: []const u8) checkpoint_policy.Policy {
    return .{ .engine = &test_allow_engine, .session = &test_empty_session, .workspace_root = root };
}

/// Ask-mode engine whose rules are evaluated last-match-wins: a leading
/// allow-everything rule followed by the test's specific rules.
const RulePolicy = struct {
    engine: test_permissions.PermissionEngine = .{},
    session: test_saved_permissions.State = .{},
    rules: [8]@import("../shared/types.zig").PermissionRule = undefined,

    const Rule = struct { permission: []const u8, pattern: []const u8, action: @import("../shared/types.zig").PermissionAction = .deny };

    fn set(self: *RulePolicy, rules: []const Rule) void {
        self.rules[0] = .{ .permission = @constCast("*"), .pattern = @constCast("**"), .action = .allow };
        for (rules, 1..) |rule, i| self.rules[i] = .{ .permission = @constCast(rule.permission), .pattern = @constCast(rule.pattern), .action = rule.action };
        self.engine.rules = .{ .rules = self.rules[0 .. rules.len + 1] };
    }

    fn policy(self: *const RulePolicy, root: []const u8) checkpoint_policy.Policy {
        return .{ .engine = &self.engine, .session = &self.session, .workspace_root = root };
    }
};

fn storage_has_blob(store_root: []const u8, bytes: []const u8) !bool {
    var store = try io_mod.openDirAbsoluteNoFollow(store_root, .{ .iterate = true });
    defer store.close(std.testing.io);
    var name_buffer: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "blob-{s}", .{std.fmt.bytesToHex(hash(bytes), .lower)});
    _ = store.statFile(std.testing.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Every name in the workspace tree, for zero-change assertions.
fn tree_listing(a: Allocator, dir: std.Io.Dir) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer mem_utils.deinitWriter(&out);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| mem_utils.free(a, name);
        names.deinit(a);
    }
    while (try walker.next(std.testing.io)) |entry| {
        const stat = try entry.dir.statFile(std.testing.io, entry.basename, .{ .follow_symlinks = false });
        try names.append(a, try std.fmt.allocPrint(a, "{s}:{t}:{o}:{d}", .{ entry.path, stat.kind, stat.permissions.toMode() & 0o777, stat.size }));
    }
    std.mem.sort([]const u8, names.items, {}, string_less);
    for (names.items) |name| try out.writer.print("{s}\n", .{name});
    return out.toOwnedSlice();
}

fn expect_restored(result: RestoreResult) !void {
    switch (result) {
        .restored => {},
        .recovery_required => |failure| {
            std.debug.print("restore requires recovery: {s}\n", .{@errorName(failure.cause)});
            return error.TestExpectedRestored;
        },
    }
}

// Scans consult Git through gitIgnoredPaths even for a non-Git fixture, so
// capture/restore integration tests belong to the subprocess-capable slow tier.
test "workspace checkpoint restores binary files ignored paths directories links and modes with recovery backup" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("binary", "\x00\xff\x80before\n");
    try f.put(".gitignore", "ignored\n!ignored\n");
    try f.put("ignored", "included despite ignore");
    try f.workspace.createDir(std.testing.io, "empty", .fromMode(0o750));
    try f.workspace.symLink(std.testing.io, "/external/never-follow-this", "link", .{});
    var executable = try f.workspace.createFile(std.testing.io, "run", .{ .permissions = .fromMode(0o755) });
    try executable.writeStreamingAll(std.testing.io, "executable");
    executable.close(std.testing.io);
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    // Shell-style effects: not mediated by edit_file/write_file.
    try f.put("binary", "current binary");
    try f.workspace.deleteFile(std.testing.io, "ignored");
    try f.workspace.deleteDir(std.testing.io, "empty");
    try f.workspace.deleteFile(std.testing.io, "link");
    try f.put("link", "regular now");
    try f.put("new", "new current file");
    try f.workspace.deleteFile(std.testing.io, "run");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 6), plan.changes.len);
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("binary", "\x00\xff\x80before\n");
    try f.expect_bytes("ignored", "included despite ignore");
    try f.expect_absent("new");
    try std.testing.expectEqual(@as(u32, 0o750), try mode(try f.workspace.statFile(std.testing.io, "empty", .{})));
    try std.testing.expectEqual(@as(u32, 0o755), try mode(try f.workspace.statFile(std.testing.io, "run", .{})));
    var link_buf: [128]u8 = undefined;
    const n = try f.workspace.readLink(std.testing.io, "link", &link_buf);
    try std.testing.expectEqualStrings("/external/never-follow-this", link_buf[0..n]);
    var undo_plan = try prepare(a, f.root, f.store, result.restored.backup.id, allow_all(f.root));
    defer undo_plan.deinit();
    var undo = try restore(a, &undo_plan, confirmed, allow_all(undo_plan.workspace_root));
    defer undo.deinit(a);
    try expect_restored(undo);
    try f.expect_bytes("binary", "current binary");
    try f.expect_bytes("new", "new current file");
    try f.expect_bytes("link", "regular now");
    try f.expect_absent("empty");
}

test "workspace checkpoint preserves git and nested storage and refuses protected descendants" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, ".git", io_mod.private_dir_permissions);
    try f.put(".git/index", "initial index");
    try f.workspace.createDir(std.testing.io, "private", io_mod.private_dir_permissions);
    const nested_store = try std.fs.path.join(a, &.{ f.root, "private" });
    defer a.free(nested_store);
    var target = try capture(a, f.root, nested_store, allow_all(f.root));
    defer target.deinit(a);
    try f.put(".git/index", "updated index");
    try f.put("private/runtime", "leave me");
    try f.put("ordinary", "remove me");
    var plan = try prepare(a, f.root, nested_store, target.id, allow_all(f.root));
    defer plan.deinit();
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes(".git/index", "updated index");
    try f.expect_bytes("private/runtime", "leave me");
    try f.expect_absent("ordinary");
    try f.workspace.createDir(std.testing.io, "new-repo", io_mod.private_dir_permissions);
    try f.workspace.createDir(std.testing.io, "new-repo/.git", io_mod.private_dir_permissions);
    try std.testing.expectError(error.ProtectedDescendant, prepare(a, f.root, nested_store, target.id, allow_all(f.root)));
}

test "workspace checkpoint excludes redirected git administration before reading bodies" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, "admin", io_mod.private_dir_permissions);
    try f.workspace.createDir(std.testing.io, "common", io_mod.private_dir_permissions);
    try f.put(".git", "gitdir: admin\n");
    try f.put("admin/commondir", "../common\n");
    try f.put("admin/index", "index");
    try f.put("common/config", "config");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("admin/index", "new index");
    try f.put("common/config", "new config");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan.changes.len);
}

test "workspace checkpoint refuses stale preview missing confirmation and active writers" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("file", "target");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("file", "preview");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectError(error.ConfirmationRequired, restore(a, &plan, .{ .user_confirmed = false, .writers_quiescent = true }, allow_all(plan.workspace_root)));
    try std.testing.expectError(error.ActiveWriters, restore(a, &plan, .{ .user_confirmed = true, .writers_quiescent = false }, allow_all(plan.workspace_root)));
    try f.put("file", "user changed after preview");
    try std.testing.expectError(error.WorkspaceChanged, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
    try f.expect_bytes("file", "user changed after preview");
}

test "workspace checkpoint rejects corrupt and symlinked blobs before any mutation" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    const cases = [_]struct { kind: enum { digest, size, symlink }, err: anyerror }{
        .{ .kind = .digest, .err = error.CorruptCheckpoint },
        .{ .kind = .size, .err = error.CorruptCheckpoint },
        .{ .kind = .symlink, .err = error.UnsafeFile },
    };
    for (cases) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        try f.put("a", "target a");
        try f.put("z", "target z");
        var target = try capture(a, f.root, f.store, allow_all(f.root));
        defer target.deinit(a);
        try f.put("a", "current a");
        try f.put("z", "current z");
        var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
        defer plan.deinit();
        const name = try artifact_name(a, "blob-", hash("target z"));
        defer a.free(name);
        var store = try io_mod.openDirAbsoluteNoFollow(f.store, .{});
        defer store.close(std.testing.io);
        switch (case.kind) {
            .digest => try store.writeFile(std.testing.io, .{ .sub_path = name, .data = "corrupt!" }),
            .size => try store.writeFile(std.testing.io, .{ .sub_path = name, .data = "short" }),
            .symlink => {
                try store.deleteFile(std.testing.io, name);
                try store.symLink(std.testing.io, "/external/not-read", name, .{});
            },
        }
        try std.testing.expectError(case.err, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
        try f.expect_bytes("a", "current a");
        try f.expect_bytes("z", "current z");
    }
}

fn storage_listing(a: Allocator, store_root: []const u8) ![]const u8 {
    var store = try io_mod.openDirAbsoluteNoFollow(store_root, .{ .iterate = true });
    defer store.close(std.testing.io);
    return tree_listing(a, store);
}

test "workspace checkpoint recapture of an unchanged tree reuses stored blobs and still restores" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, "dir", io_mod.private_dir_permissions);
    try f.put("dir/one", "first file");
    try f.put("two", "second file");
    var first = try capture(a, f.root, f.store, allow_all(f.root));
    defer first.deinit(a);
    var store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    const blob = try artifact_name(a, "blob-", hash("first file"));
    defer a.free(blob);
    const before = try storage_listing(a, f.store);
    defer a.free(before);
    const original_blob = try store.statFile(std.testing.io, blob, .{ .follow_symlinks = false });
    var second = try capture(a, f.root, f.store, allow_all(f.root));
    defer second.deinit(a);
    try std.testing.expectEqualStrings(first.id, second.id);
    // Exercise both conflicting and identical publications against the actual
    // captured artifact, without another fixture or redundant durable writes.
    for ([_][]const u8{ "replacement must not win", "first file" }) |replacement| {
        try std.testing.expectError(error.PathAlreadyExists, write_exclusive(store, blob, replacement));
    }
    const after = try storage_listing(a, f.store);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const reused_blob = try store.statFile(std.testing.io, blob, .{ .follow_symlinks = false });
    try std.testing.expectEqual(original_blob.inode, reused_blob.inode);
    try std.testing.expectEqual(@as(u64, 1), reused_blob.nlink);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(reused_blob.permissions.toMode() & 0o777)));
    var iter = store.iterate();
    while (try iter.next(std.testing.io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".checkpoint-publish-"));
    }
    try f.put("dir/one", "changed");
    try f.workspace.deleteFile(std.testing.io, "two");
    const stored = try read_regular(a, store, blob, 64);
    defer a.free(stored);
    try std.testing.expectEqualStrings("first file", stored);
    var plan = try prepare(a, f.root, f.store, second.id, allow_all(f.root));
    defer plan.deinit();
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("dir/one", "first file");
    try f.expect_bytes("two", "second file");
}

test "workspace checkpoint capture refuses an existing blob of the wrong size or kind" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("file", "payload bytes");
    const name = try artifact_name(a, "blob-", hash("payload bytes"));
    defer a.free(name);
    var store = try io_mod.openDirAbsoluteNoFollow(f.store, .{});
    defer store.close(std.testing.io);
    try store.writeFile(std.testing.io, .{ .sub_path = name, .data = "short", .flags = .{ .permissions = private_file } });
    try std.testing.expectError(error.CorruptCheckpoint, capture(a, f.root, f.store, allow_all(f.root)));
    try store.deleteFile(std.testing.io, name);
    try store.createDir(std.testing.io, name, io_mod.private_dir_permissions);
    try std.testing.expectError(error.UnsafeFile, capture(a, f.root, f.store, allow_all(f.root)));
}

test "workspace checkpoint binds root refuses symlink ancestors and corrupt manifests" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var other = try Fixture.init();
    defer other.deinit();
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try std.testing.expectError(error.WorkspaceRootMismatch, prepare(a, other.root, f.store, target.id, allow_all(other.root)));
    try f.tmp.dir.symLink(std.testing.io, "workspace", "alias", .{});
    const alias = try std.fs.path.join(a, &.{ std.fs.path.dirname(f.root).?, "alias" });
    defer a.free(alias);
    if (capture(a, alias, f.store, allow_all(alias))) |value| {
        var unexpected = value;
        unexpected.deinit(a);
        return error.TestExpectedError;
    } else |_| {}
    const name = try std.fmt.allocPrint(a, "manifest-{s}", .{target.id});
    defer a.free(name);
    var store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    try store.writeFile(std.testing.io, .{ .sub_path = name, .data = "corrupt" });
    try std.testing.expectError(error.CorruptCheckpoint, prepare(a, f.root, f.store, target.id, allow_all(f.root)));
    try std.testing.expectError(error.InvalidCheckpointId, prepare(a, f.root, f.store, "../escape", allow_all(f.root)));
    const unknown = "REIRIN-WORKSPACE-2\n";
    const unknown_name = try artifact_name(a, "manifest-", hash(unknown));
    defer a.free(unknown_name);
    try write_exclusive(store, unknown_name, unknown);
    const unknown_id = std.fmt.bytesToHex(hash(unknown), .lower);
    try std.testing.expectError(error.UnsupportedSchema, prepare(a, f.root, f.store, &unknown_id, allow_all(f.root)));
}

test "workspace checkpoint handles every absent file directory and symlink transition" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    const kinds = [_]?Kind{ null, .file, .directory, .symlink };
    for (kinds) |target_kind| {
        for (kinds) |current_kind| {
            var f = try Fixture.init();
            defer f.deinit();
            try fixture_entry(f, target_kind, "target");
            var target = try capture(a, f.root, f.store, allow_all(f.root));
            defer target.deinit(a);
            try remove_fixture_entry(f, target_kind);
            try fixture_entry(f, current_kind, "current");
            var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
            defer plan.deinit();
            var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
            defer result.deinit(a);
            try expect_restored(result);
            if (target_kind) |kind| switch (kind) {
                .file => try f.expect_bytes("entry", "target"),
                .directory => try f.expect_bytes("entry/child", "target"),
                .symlink => {
                    var buffer: [64]u8 = undefined;
                    const n = try f.workspace.readLink(std.testing.io, "entry", &buffer);
                    try std.testing.expectEqualStrings("target", buffer[0..n]);
                },
            } else try f.expect_absent("entry");
        }
    }
}

fn fixture_entry(f: Fixture, kind: ?Kind, bytes: []const u8) !void {
    if (kind) |k| switch (k) {
        .file => try f.put("entry", bytes),
        .directory => {
            try f.workspace.createDir(std.testing.io, "entry", io_mod.private_dir_permissions);
            try f.put("entry/child", bytes);
        },
        .symlink => try f.workspace.symLink(std.testing.io, bytes, "entry", .{}),
    };
}

fn remove_fixture_entry(f: Fixture, kind: ?Kind) !void {
    if (kind) |k| switch (k) {
        .directory => {
            try f.workspace.deleteFile(std.testing.io, "entry/child");
            try f.workspace.deleteDir(std.testing.io, "entry");
        },
        .file, .symlink => try f.workspace.deleteFile(std.testing.io, "entry"),
    };
}

test "workspace checkpoint excludes actual profile but captures ordinary reirin named directories" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    _ = try test_env.stableEmptyTestEnviron();
    defer test_env.restoreTestEnviron();
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, "home", io_mod.private_dir_permissions);
    try f.workspace.createDir(std.testing.io, "home/.reirin", io_mod.private_dir_permissions);
    try f.workspace.createDir(std.testing.io, ".reirin", io_mod.private_dir_permissions);
    try f.put("home/.reirin/session", "runtime before");
    try f.put(".reirin/ordinary", "project before");
    try f.workspace.symLink(std.testing.io, "home", "home-alias", .{});
    const home_alias = try std.fs.path.join(a, &.{ f.root, "home-alias" });
    defer a.free(home_alias);
    try test_env.setTestHome(home_alias);
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("home/.reirin/session", "runtime after");
    try f.put(".reirin/ordinary", "project after");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("home/.reirin/session", "runtime after");
    try f.expect_bytes(".reirin/ordinary", "project before");
    const runtime_root = try std.fs.path.join(a, &.{ f.root, "home", ".reirin" });
    defer a.free(runtime_root);
    try std.testing.expectError(error.ExcludedWorkspaceRoot, capture(a, runtime_root, f.store, allow_all(runtime_root)));
}

test "workspace checkpoint rejects symlink substitution without touching external target" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var external = try Fixture.init();
    defer external.deinit();
    try external.put("payload", "external stays");
    try f.workspace.createDir(std.testing.io, "dir", io_mod.private_dir_permissions);
    try f.put("dir/payload", "target");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("dir/payload", "preview");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    try f.workspace.deleteFile(std.testing.io, "dir/payload");
    try f.workspace.deleteDir(std.testing.io, "dir");
    try f.workspace.symLink(std.testing.io, external.root, "dir", .{});
    try std.testing.expectError(error.WorkspaceChanged, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
    try external.expect_bytes("payload", "external stays");
    // A fresh confirmation can replace the link OBJECT with a directory.
    var fresh = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer fresh.deinit();
    var result = try restore(a, &fresh, confirmed, allow_all(fresh.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("dir/payload", "target");
    try external.expect_bytes("payload", "external stays");
}

test "workspace checkpoint rejects valid digest manifests with traversal and symlink ancestors" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ctx = try Context.init(arena.allocator(), f.root, f.store, allow_all(f.root));
    defer ctx.deinit();
    var manifest = try scan(arena.allocator(), ctx);
    var oversized_path: [limits.path_bytes + 1]u8 = @splat('x');
    const bad_paths = [_]struct { path: []const u8, err: anyerror }{
        .{ .path = "../escape", .err = error.InvalidPath },
        .{ .path = "/absolute", .err = error.InvalidPath },
        .{ .path = "a//b", .err = error.InvalidPath },
        .{ .path = "a/./b", .err = error.InvalidPath },
        .{ .path = ".git/index", .err = error.CorruptCheckpoint },
        .{ .path = &oversized_path, .err = error.CheckpointLimitExceeded },
    };
    for (bad_paths) |case| {
        const entry = [_]Entry{.{ .path = case.path, .kind = .file }};
        manifest.entries = &entry;
        const id = try save_manifest(arena.allocator(), ctx.storage, manifest);
        if (prepare(a, f.root, f.store, id, allow_all(f.root))) |value| {
            var unexpected = value;
            unexpected.deinit();
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(case.err, err);
    }
    const entries = [_]Entry{
        .{ .path = "link", .kind = .symlink, .link = "/external" },
        .{ .path = "link/child", .kind = .file },
    };
    manifest.entries = &entries;
    const id = try save_manifest(arena.allocator(), ctx.storage, manifest);
    try std.testing.expectError(error.CorruptCheckpoint, prepare(a, f.root, f.store, id, allow_all(f.root)));
    try f.expect_absent("link");
}

test "workspace checkpoint protects hard-linked file bytes and inode identity" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    // A hard-linked file is left out of the snapshot and never touched by restore.
    try f.workspace.createDir(std.testing.io, "deps", io_mod.private_dir_permissions);
    try f.put("deps/linked", "shared v1");
    try f.workspace.hardLink("deps/linked", f.workspace, "store-copy", std.testing.io, .{});
    try f.put("plain", "before");
    var linked_checkpoint = try capture(a, f.root, f.store, allow_all(f.root));
    defer linked_checkpoint.deinit(a);
    try f.put("plain", "after");
    try f.put("deps/linked", "shared v2");
    var linked_plan = try prepare(a, f.root, f.store, linked_checkpoint.id, allow_all(f.root));
    defer linked_plan.deinit();
    var plain_changes: usize = 0;
    for (linked_plan.changes) |change| {
        try std.testing.expect(!std.mem.eql(u8, change.path, "deps/linked"));
        try std.testing.expect(!std.mem.eql(u8, change.path, "store-copy"));
        if (std.mem.eql(u8, change.path, "plain")) plain_changes += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), plain_changes);
    var result = try restore(a, &linked_plan, confirmed, allow_all(linked_plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("plain", "before");
    const linked_stat = try f.workspace.statFile(std.testing.io, "deps/linked", .{ .follow_symlinks = false });
    const store_stat = try f.workspace.statFile(std.testing.io, "store-copy", .{ .follow_symlinks = false });
    try std.testing.expectEqual(store_stat.inode, linked_stat.inode);
    var linked_file = try f.workspace.openFile(std.testing.io, "deps/linked", .{});
    defer linked_file.close(std.testing.io);
    const linked_bytes = try io_mod.readFileToEnd(a, &linked_file, 64);
    defer a.free(linked_bytes);
    try std.testing.expectEqualStrings("shared v2", linked_bytes);
}

test "workspace checkpoint rejects replaced workspace root and nonprivate storage" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.tmp.dir.rename("workspace", f.tmp.dir, "moved", std.testing.io);
    try f.tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
    try std.testing.expectError(error.WorkspaceRootMismatch, prepare(a, f.root, f.store, target.id, allow_all(f.root)));
    var store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    try store.setPermissions(std.testing.io, .fromMode(0o755));
    try std.testing.expectError(error.StorageNotPrivate, capture(a, f.root, f.store, allow_all(f.root)));
}

test "workspace checkpoint recognizes git case aliases only on case insensitive filesystems" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, ".GIT", io_mod.private_dir_permissions);
    try f.put(".GIT/marker", "old");
    const upper = try f.workspace.statFile(std.testing.io, ".GIT", .{ .follow_symlinks = false });
    const administrative = if (f.workspace.statFile(std.testing.io, ".git", .{ .follow_symlinks = false })) |lower|
        lower.inode == upper.inode
    else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put(".GIT/marker", "new");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, if (administrative) 0 else 1), plan.changes.len);
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes(".GIT/marker", if (administrative) "new" else "old");
}

test "workspace checkpoint orphan publication temporaries cannot poison immutable artifacts" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("file", "complete payload");
    const store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    // Simulate SIGKILL during a temp write. No final digest name exists yet.
    try store.writeFile(std.testing.io, .{ .sub_path = ".checkpoint-publish-dead-writer", .data = "partial" });
    var captured = try capture(a, f.root, f.store, allow_all(f.root));
    defer captured.deinit(a);
    var plan = try prepare(a, f.root, f.store, captured.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan.changes.len);
    const final_name = try artifact_name(a, "blob-", hash("complete payload"));
    defer a.free(final_name);
    const complete = try read_regular(a, store, final_name, 128);
    defer a.free(complete);
    try std.testing.expectEqualStrings("complete payload", complete);
}

test "workspace checkpoint capture refuses read denied paths and never copies their bytes" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    const cases = [_]struct { deny: RulePolicy.Rule, err: anyerror }{
        .{ .deny = .{ .permission = "read", .pattern = "secret" }, .err = error.CheckpointPermissionDenied },
        .{ .deny = .{ .permission = "read_file", .pattern = "private/**" }, .err = error.CheckpointPermissionDenied },
        .{ .deny = .{ .permission = "read", .pattern = "private" }, .err = error.CheckpointPermissionDenied },
        .{ .deny = .{ .permission = "read", .pattern = "link" }, .err = error.CheckpointPermissionDenied },
        .{ .deny = .{ .permission = "read", .pattern = "secret", .action = .ask }, .err = error.CheckpointPermissionRequired },
    };
    for (cases) |case| {
        var f = try Fixture.init();
        defer f.deinit();
        // "a-public" sorts first: a refusal must not depend on scan order.
        try f.put("a-public", "public bytes");
        try f.put("secret", "TOP SECRET FILE");
        try f.workspace.createDir(std.testing.io, "private", io_mod.private_dir_permissions);
        try f.put("private/key", "TOP SECRET KEY");
        try f.workspace.symLink(std.testing.io, "secret", "link", .{});
        var rules: RulePolicy = .{};
        rules.set(&.{case.deny});
        try std.testing.expectError(case.err, capture(a, f.root, f.store, rules.policy(f.root)));
        try std.testing.expect(!try storage_has_blob(f.store, "TOP SECRET FILE"));
        try std.testing.expect(!try storage_has_blob(f.store, "TOP SECRET KEY"));
        // Deny is refusal, never silent exclusion: the same workspace captures
        // fully once current policy permits it.
        var ok = try capture(a, f.root, f.store, allow_all(f.root));
        ok.deinit(a);
        try std.testing.expect(try storage_has_blob(f.store, "TOP SECRET FILE"));
    }
}

test "workspace checkpoint restore rechecks current policy and changes nothing when any target is denied" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    const denies = [_]RulePolicy.Rule{
        // Last file replacement in apply order.
        .{ .permission = "edit", .pattern = "z-file" },
        // Directory creation, and the alias the configured tool name uses.
        .{ .permission = "write_file", .pattern = "dir" },
        // Removal of a current-only directory's child.
        .{ .permission = "edit_file", .pattern = "gone/**" },
        // Symlink replacement.
        .{ .permission = "edit", .pattern = "link" },
        // Staging paths only; the final targets remain allowed.
        .{ .permission = "edit", .pattern = "*.reirin-checkpoint-stage-*" },
        // Root mode change (also an ancestor of every mutation).
        .{ .permission = "edit", .pattern = "." },
        // Unresolved ask is not authority either.
        .{ .permission = "edit", .pattern = "z-file", .action = .ask },
        // Restore reads its target blob on behalf of the path.
        .{ .permission = "read", .pattern = "z-file" },
    };
    for (denies) |deny| {
        var f = try Fixture.init();
        defer f.deinit();
        try f.put("a-file", "target a");
        try f.workspace.createDir(std.testing.io, "dir", .fromMode(0o750));
        try f.put("dir/child", "target child");
        try f.workspace.symLink(std.testing.io, "a-file", "link", .{});
        try f.put("z-file", "target z");
        var target = try capture(a, f.root, f.store, allow_all(f.root));
        defer target.deinit(a);
        try f.put("a-file", "current a");
        try f.workspace.deleteFile(std.testing.io, "dir/child");
        try f.workspace.deleteDir(std.testing.io, "dir");
        try f.workspace.deleteFile(std.testing.io, "link");
        try f.workspace.symLink(std.testing.io, "z-file", "link", .{});
        try f.workspace.createDir(std.testing.io, "gone", io_mod.private_dir_permissions);
        try f.put("gone/new", "current only");
        try f.put("z-file", "current z");
        try f.workspace.setPermissions(std.testing.io, .fromMode(0o750));
        defer f.workspace.setPermissions(std.testing.io, io_mod.private_dir_permissions) catch {};
        var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
        defer plan.deinit();
        var rules: RulePolicy = .{};
        rules.set(&.{deny});
        const expected_error: anyerror = if (deny.action == .ask) error.CheckpointPermissionRequired else error.CheckpointPermissionDenied;
        // Preparation under the same current rules also refuses early.
        const prepared = prepare(a, f.root, f.store, target.id, rules.policy(f.root));
        if (prepared) |value| {
            var unexpected = value;
            unexpected.deinit();
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(expected_error, err);
        const before = try tree_listing(a, f.workspace);
        defer a.free(before);
        if (restore(a, &plan, confirmed, rules.policy(f.root))) |value| {
            var unexpected = value;
            unexpected.deinit(a);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(expected_error, err);
        const after = try tree_listing(a, f.workspace);
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        try f.expect_bytes("a-file", "current a");
        try f.expect_bytes("z-file", "current z");
        try f.expect_bytes("gone/new", "current only");
        try std.testing.expectEqual(@as(u32, 0o750), try mode(try f.workspace.stat(std.testing.io)));
        var journals = try list_journals(a, f.root, f.store, allow_all(f.root));
        defer journals.deinit();
        try std.testing.expectEqual(@as(usize, 0), journals.items.len);
        // The same plan still restores once current policy permits it.
        var result = try restore(a, &plan, confirmed, allow_all(f.root));
        defer result.deinit(a);
        try expect_restored(result);
        try f.expect_bytes("z-file", "target z");
        try f.expect_bytes("dir/child", "target child");
        try f.expect_absent("gone");
    }
}

test "workspace checkpoint recovery APIs enforce current read and mutation policy" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("a", "old a");
    try f.put("b", "old b");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("a", "new a");
    try f.put("b", "new b");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    var failed = try restore_internal(a, &plan, confirmed, 1, allow_all(f.root));
    defer failed.deinit(a);
    const failed_name = failed.recovery_required.receipt.journal_name;
    var read_deny: RulePolicy = .{};
    read_deny.set(&.{.{ .permission = "read", .pattern = "b" }});
    var write_deny: RulePolicy = .{};
    write_deny.set(&.{.{ .permission = "edit", .pattern = "a" }});
    // Listing validates backup manifests entry by entry, so it reads on
    // behalf of "b" and must refuse rather than hide the pending journal.
    try std.testing.expectError(error.CheckpointPermissionDenied, list_journals(a, f.root, f.store, read_deny.policy(f.root)));
    try std.testing.expectError(error.CheckpointPermissionDenied, prepare_recovery(a, f.root, f.store, failed_name, read_deny.policy(f.root)));
    try std.testing.expectError(error.CheckpointPermissionDenied, prepare_recovery(a, f.root, f.store, failed_name, write_deny.policy(f.root)));
    var recovery = try prepare_recovery(a, f.root, f.store, failed_name, allow_all(f.root));
    defer recovery.deinit();
    try std.testing.expectError(error.CheckpointPermissionDenied, restore(a, &recovery, confirmed, write_deny.policy(f.root)));
    try f.expect_bytes("a", "old a");
    try f.expect_bytes("b", "new b");
    var recovered = try restore(a, &recovery, confirmed, allow_all(f.root));
    defer recovered.deinit(a);
    try expect_restored(recovered);
    try std.testing.expectError(error.CheckpointPermissionDenied, resolve_recovery(a, f.root, f.store, failed_name, recovered.restored.journal_name, read_deny.policy(f.root)));
    {
        var pending = try list_journals(a, f.root, f.store, allow_all(f.root));
        defer pending.deinit();
        try std.testing.expect(pending.has_incomplete());
    }
    try resolve_recovery(a, f.root, f.store, failed_name, recovered.restored.journal_name, allow_all(f.root));
    var resolved = try list_journals(a, f.root, f.store, allow_all(f.root));
    defer resolved.deinit();
    try std.testing.expect(!resolved.has_incomplete());
}

test "workspace checkpoint policy must be bound to the same workspace root" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var other = try Fixture.init();
    defer other.deinit();
    try std.testing.expectError(error.CheckpointPolicyRootMismatch, capture(a, f.root, f.store, allow_all(other.root)));
}

test "workspace checkpoint journal recovery distinguishes incomplete completed and recovered" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("a", "old a");
    try f.put("b", "old b");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("a", "new a");
    try f.put("b", "new b");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    var failed = try restore_internal(a, &plan, confirmed, 1, allow_all(plan.workspace_root));
    defer failed.deinit(a);
    try std.testing.expect(failed == .recovery_required);
    try std.testing.expectEqual(error.InjectedRestoreFailure, failed.recovery_required.cause);
    try f.expect_bytes("a", "old a");
    try f.expect_bytes("b", "new b");
    const failed_name = failed.recovery_required.receipt.journal_name;
    {
        var pending = try list_journals(a, f.root, f.store, allow_all(f.root));
        defer pending.deinit();
        try std.testing.expect(pending.has_incomplete());
        try std.testing.expectEqual(@as(usize, 1), pending.items.len);
        try std.testing.expectEqualStrings(failed.recovery_required.receipt.backup.id, pending.items[0].backup_id);
        try std.testing.expectEqual(JournalState.incomplete, pending.items[0].state);
        try std.testing.expectEqualStrings(target.id, pending.items[0].target_id);
    }
    var recovery_plan = try prepare_recovery(a, f.root, f.store, failed_name, allow_all(f.root));
    defer recovery_plan.deinit();
    var recovered = try restore(a, &recovery_plan, confirmed, allow_all(recovery_plan.workspace_root));
    defer recovered.deinit(a);
    try expect_restored(recovered);
    // Resolving is not just trusting a success receipt: later edits hold it open.
    try f.put("b", "later user edit");
    try std.testing.expectError(error.WorkspaceChanged, resolve_recovery(a, f.root, f.store, failed_name, recovered.restored.journal_name, allow_all(f.root)));
    try f.expect_bytes("b", "later user edit");
    {
        var pending = try list_journals(a, f.root, f.store, allow_all(f.root));
        defer pending.deinit();
        try std.testing.expect(pending.has_incomplete());
    }
    try f.put("b", "new b");
    try resolve_recovery(a, f.root, f.store, failed_name, recovered.restored.journal_name, allow_all(f.root));
    try resolve_recovery(a, f.root, f.store, failed_name, recovered.restored.journal_name, allow_all(f.root));
    var resolved = try list_journals(a, f.root, f.store, allow_all(f.root));
    defer resolved.deinit();
    try std.testing.expect(!resolved.has_incomplete());
    try std.testing.expectEqual(@as(usize, 2), resolved.items.len);
    var completed_count: usize = 0;
    var recovered_count: usize = 0;
    for (resolved.items) |journal| switch (journal.state) {
        .incomplete => return error.TestUnexpectedIncompleteJournal,
        .completed => completed_count += 1,
        .recovered => {
            recovered_count += 1;
            try std.testing.expectEqualStrings(recovered.restored.journal_name, journal.recovered_by.?);
        },
    };
    try std.testing.expectEqual(@as(usize, 1), completed_count);
    try std.testing.expectEqual(@as(usize, 1), recovered_count);
    // Completed restore backups are not pending, but remain available on demand.
    var undo = try prepare_recovery(a, f.root, f.store, recovered.restored.journal_name, allow_all(f.root));
    defer undo.deinit();
    try std.testing.expectEqualStrings(recovered.restored.backup.id, undo.target_id);
    try f.expect_bytes("a", "new a");
    try f.expect_bytes("b", "new b");
}

test "workspace checkpoint journal recovery rejects wrong receipts corrupt markers and foreign roots" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var other = try Fixture.init();
    defer other.deinit();
    try f.put("file", "old");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("file", "new");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    var failed = try restore_internal(a, &plan, confirmed, 0, allow_all(plan.workspace_root));
    defer failed.deinit(a);
    const failed_name = failed.recovery_required.receipt.journal_name;
    // A successful unrelated restore is not proof of restoring this backup.
    var unrelated = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer unrelated.deinit(a);
    try expect_restored(unrelated);
    try std.testing.expectError(error.RecoveryReceiptMismatch, resolve_recovery(a, f.root, f.store, failed_name, unrelated.restored.journal_name, allow_all(f.root)));
    try std.testing.expectError(error.WorkspaceRootMismatch, prepare_recovery(a, other.root, f.store, failed_name, allow_all(other.root)));
    try std.testing.expectError(error.InvalidJournalName, prepare_recovery(a, f.root, f.store, "../escape", allow_all(f.root)));
    const store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    const marker = try std.fmt.allocPrint(a, "{s}.complete", .{failed_name});
    defer a.free(marker);
    try write_exclusive(store, marker, "partial");
    try std.testing.expectError(error.CorruptJournal, list_journals(a, f.root, f.store, allow_all(f.root)));
    try std.testing.expectError(error.CorruptJournal, prepare_recovery(a, f.root, f.store, failed_name, allow_all(f.root)));
}

test "workspace checkpoint journal recovery preflights backup blobs and refuses malformed journals" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("file", "old");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("file", "new");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    var failed = try restore_internal(a, &plan, confirmed, 0, allow_all(plan.workspace_root));
    defer failed.deinit(a);
    const store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    const blob = try artifact_name(a, "blob-", hash("new"));
    defer a.free(blob);
    try store.writeFile(std.testing.io, .{ .sub_path = blob, .data = "bad" });
    try std.testing.expectError(error.CorruptCheckpoint, prepare_recovery(a, f.root, f.store, failed.recovery_required.receipt.journal_name, allow_all(f.root)));
    try f.expect_bytes("file", "new");
    try store.writeFile(std.testing.io, .{ .sub_path = failed.recovery_required.receipt.journal_name, .data = "torn journal" });
    try std.testing.expectError(error.CorruptJournal, list_journals(a, f.root, f.store, allow_all(f.root)));
}

// Run ONLY inside an isolated user+mount namespace:
// unshare -Urnm env REIRIN_CHECKPOINT_MOUNT_TEST=1 zig test <root> -lc \
//   --test-filter 'workspace checkpoint Linux bind mounts'
// No mount operation is attempted by ordinary test runs.
test "workspace checkpoint Linux bind mounts reject same-device directory file and root changes" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "bind-mount checkpoint coverage requires Linux");
    // The standalone Zig test runner does not install main's environment into
    // io_mod. Read only this test opt-in directly from the launching process.
    const enabled = std.c.getenv("REIRIN_CHECKPOINT_MOUNT_TEST") orelse return test_tier.skip(.missing_fixture, "requires an isolated mount namespace and REIRIN_CHECKPOINT_MOUNT_TEST=1");
    if (!std.mem.eql(u8, std.mem.span(enabled), "1")) return test_tier.skip(.missing_fixture, "requires an isolated mount namespace and REIRIN_CHECKPOINT_MOUNT_TEST=1");
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var outside = try Fixture.init();
    defer outside.deinit();
    try outside.put("payload", "outside stays");
    try f.workspace.createDir(std.testing.io, "dir", io_mod.private_dir_permissions);
    try f.put("dir/payload", "target");
    try f.put("file", "target file");
    var target = try capture(a, f.root, f.store, allow_all(f.root));
    defer target.deinit(a);
    try f.put("dir/payload", "current");
    var plan = try prepare(a, f.root, f.store, target.id, allow_all(f.root));
    defer plan.deinit();
    const directory = try std.fs.path.join(a, &.{ f.root, "dir" });
    defer a.free(directory);
    {
        try test_bind_mount(a, outside.root, directory);
        defer test_unmount(a, directory) catch {};
        try std.testing.expectEqual(try pathing.descriptorDevice(f.workspace.handle), try pathing.directoryEntryDevice(f.workspace, "dir"));
        try std.testing.expectError(error.MountBoundary, capture(a, f.root, f.store, allow_all(f.root)));
        try std.testing.expectError(error.MountBoundary, prepare(a, f.root, f.store, target.id, allow_all(f.root)));
        try std.testing.expectError(error.MountBoundary, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ctx = try Context.init(arena.allocator(), f.root, f.store, allow_all(f.root));
        defer ctx.deinit();
        try std.testing.expectError(error.MountBoundary, open_parent(ctx, "dir/payload"));
        try outside.expect_bytes("payload", "outside stays");
    }
    const source = try std.fs.path.join(a, &.{ outside.root, "payload" });
    defer a.free(source);
    const file = try std.fs.path.join(a, &.{ f.root, "file" });
    defer a.free(file);
    {
        try test_bind_mount(a, source, file);
        defer test_unmount(a, file) catch {};
        try std.testing.expectEqual(try pathing.descriptorDevice(f.workspace.handle), try pathing.directoryEntryDevice(f.workspace, "file"));
        try std.testing.expectError(error.MountBoundary, capture(a, f.root, f.store, allow_all(f.root)));
        try std.testing.expectError(error.MountBoundary, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
        try outside.expect_bytes("payload", "outside stays");
    }
    // Bind the same root onto itself: inode and device stay identical, but the
    // preview must no longer authorize writes through a changed mount binding.
    try test_bind_mount(a, f.root, f.root);
    defer test_unmount(a, f.root) catch {};
    try std.testing.expectError(error.MountBoundary, restore(a, &plan, confirmed, allow_all(plan.workspace_root)));
}

fn test_bind_mount(a: Allocator, source: []const u8, target: []const u8) !void {
    const src = try a.dupeZ(u8, source);
    defer mem_utils.free(a, src);
    const dst = try a.dupeZ(u8, target);
    defer mem_utils.free(a, dst);
    const rc = std.os.linux.mount(src, dst, null, std.os.linux.MS.BIND, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.TestBindMountFailed;
}

fn test_unmount(a: Allocator, path: []const u8) !void {
    const name = try a.dupeZ(u8, path);
    defer mem_utils.free(a, name);
    if (std.os.linux.errno(std.os.linux.umount2(name, 0)) != .SUCCESS) return error.TestUnmountFailed;
}

test "workspace checkpoint protects oversized files and directories instead of failing" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    var large = try f.workspace.createFile(std.testing.io, "large", .{});
    try large.setLength(std.testing.io, limits.file_bytes + 1);
    large.close(std.testing.io);
    try f.workspace.createDir(std.testing.io, "cache", io_mod.private_dir_permissions);
    try f.workspace.createDir(std.testing.io, "cache/deep", io_mod.private_dir_permissions);
    // Sparse files: sized by stat, never read, since the directory is excluded.
    const part_bytes = limits.file_bytes - 1;
    for (0..limits.dir_bytes / part_bytes + 1) |i| {
        var name_buffer: [32]u8 = undefined;
        var part = try f.workspace.createFile(std.testing.io, try std.fmt.bufPrint(&name_buffer, "cache/deep/part{d}", .{i}), .{});
        try part.setLength(std.testing.io, part_bytes);
        part.close(std.testing.io);
    }
    try f.put("cache/deep/extra", "xx");
    try f.put("cache/kept", "kept before");
    try f.put("plain", "before");
    var checkpoint = try capture(a, f.root, f.store, allow_all(f.root));
    defer checkpoint.deinit(a);
    try f.put("plain", "after");
    try f.put("cache/kept", "kept after");
    try f.put("cache/deep/extra", "changed");
    try f.put("cache/deep/new", "new cache file");
    var plan = try prepare(a, f.root, f.store, checkpoint.id, allow_all(f.root));
    defer plan.deinit();
    // Only the oversized deepest directory is excluded; its small sibling stays.
    try std.testing.expectEqual(@as(usize, 2), plan.changes.len);
    try std.testing.expectEqualStrings("cache/kept", plan.changes[0].path);
    try std.testing.expectEqualStrings("plain", plan.changes[1].path);
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("plain", "before");
    try f.expect_bytes("cache/kept", "kept before");
    try f.expect_bytes("cache/deep/extra", "changed");
    try f.expect_bytes("cache/deep/new", "new cache file");
    try std.testing.expectEqual(@as(u64, limits.file_bytes + 1), (try f.workspace.statFile(std.testing.io, "large", .{})).size);
}

test "workspace checkpoint protects untracked Git-ignored paths" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const git = workspace_files.trustedGitExecutable() orelse return test_tier.skip(.missing_tool, "Git is unavailable for checkpoint ignore coverage");
    try test_git(a, f.root, &.{ git, "init", "--quiet" });
    try f.put(".gitignore", "build/\n*.log\n");
    try f.workspace.createDir(std.testing.io, "build", io_mod.private_dir_permissions);
    try f.put("build/out", "output v1");
    try f.put("debug.log", "log v1");
    try f.put("source", "before");
    var checkpoint = try capture(a, f.root, f.store, allow_all(f.root));
    defer checkpoint.deinit(a);
    try f.put("source", "after");
    try f.put("build/out", "output v2");
    try f.workspace.deleteFile(std.testing.io, "debug.log");
    var plan = try prepare(a, f.root, f.store, checkpoint.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.changes.len);
    try std.testing.expectEqualStrings("source", plan.changes[0].path);
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("source", "before");
    try f.expect_bytes("build/out", "output v2");
    try f.expect_absent("debug.log");
}

test "workspace checkpoint honours ignore files outside a Git work tree" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    // Fixtures live under the repository's ignored .zig-cache (or outside any
    // repository), so Git cannot list them and the ignore files decide.
    try f.put(".gitignore", "build/\n*.pyc\n");
    try f.put(".ignore", "!keep.pyc\n");
    try f.workspace.createDirPath(std.testing.io, "build/deep");
    try f.put("build/deep/out", "output v1");
    try f.put("x.pyc", "bytecode v1");
    try f.put("keep.pyc", "kept v1");
    try f.put("source", "before");
    var checkpoint = try capture(a, f.root, f.store, allow_all(f.root));
    defer checkpoint.deinit(a);
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ctx = try Context.init(arena.allocator(), f.root, f.store, allow_all(f.root));
        defer ctx.deinit();
        const manifest = try load_manifest(arena.allocator(), ctx, checkpoint.id);
        try std.testing.expectEqual(@as(usize, 2), manifest.excluded.len);
        try std.testing.expectEqualStrings("build", manifest.excluded[0]);
        try std.testing.expectEqualStrings("x.pyc", manifest.excluded[1]);
        for (manifest.entries) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.path, "build"));
        try std.testing.expect(lookup(manifest, "keep.pyc") != null);
    }
    try std.testing.expect(!try storage_has_blob(f.store, "output v1"));
    try f.put("source", "after");
    try f.put("keep.pyc", "kept v2");
    try f.put("build/deep/out", "output v2");
    try f.put("build/new", "new build file");
    try f.workspace.deleteFile(std.testing.io, "x.pyc");
    var plan = try prepare(a, f.root, f.store, checkpoint.id, allow_all(f.root));
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 2), plan.changes.len);
    try std.testing.expectEqualStrings("keep.pyc", plan.changes[0].path);
    try std.testing.expectEqualStrings("source", plan.changes[1].path);
    var result = try restore(a, &plan, confirmed, allow_all(plan.workspace_root));
    defer result.deinit(a);
    try expect_restored(result);
    try f.expect_bytes("source", "before");
    try f.expect_bytes("keep.pyc", "kept v1");
    try f.expect_bytes("build/deep/out", "output v2");
    try f.expect_bytes("build/new", "new build file");
    try f.expect_absent("x.pyc");
}

fn test_git(a: Allocator, cwd: []const u8, argv: []const []const u8) !void {
    const result = try std.process.run(a, std.testing.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer mem_utils.free(a, result.stdout);
    defer mem_utils.free(a, result.stderr);
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
}

fn test_hardlink(dir: std.Io.Dir, existing: []const u8, new_name: []const u8) !void {
    var existing_buf: [limits.path_bytes + 1]u8 = undefined;
    var new_buf: [limits.path_bytes + 1]u8 = undefined;
    const existing_z = try std.fmt.bufPrintZ(&existing_buf, "{s}", .{existing});
    const new_z = try std.fmt.bufPrintZ(&new_buf, "{s}", .{new_name});
    if (comptime builtin.os.tag == .linux) {
        if (std.os.linux.errno(std.os.linux.linkat(dir.handle, existing_z, dir.handle, new_z, 0)) != .SUCCESS) {
            return error.TestHardlinkFailed;
        }
    } else {
        const c = struct {
            extern "c" fn linkat(c_int, [*:0]const u8, c_int, [*:0]const u8, c_int) c_int;
        };
        if (c.linkat(dir.handle, existing_z, dir.handle, new_z, 0) != 0) {
            return error.TestHardlinkFailed;
        }
    }
}

fn test_set_mtime_ns(dir: std.Io.Dir, name: []const u8, mtime_ns: i96) !void {
    var name_buf: [limits.path_bytes + 1]u8 = undefined;
    const name_z = try std.fmt.bufPrintZ(&name_buf, "{s}", .{name});
    const sec: isize = @intCast(@divFloor(mtime_ns, std.time.ns_per_s));
    const nsec: isize = @intCast(@mod(mtime_ns, std.time.ns_per_s));
    if (comptime builtin.os.tag == .linux) {
        const ts = [2]std.os.linux.timespec{
            .{ .sec = sec, .nsec = nsec },
            .{ .sec = sec, .nsec = nsec },
        };
        if (std.os.linux.errno(std.os.linux.utimensat(dir.handle, name_z, &ts, std.os.linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS) {
            return error.TestUtimensatFailed;
        }
    } else {
        const c = struct {
            const timespec = extern struct { tv_sec: isize, tv_nsec: isize };
            extern "c" fn utimensat(c_int, [*:0]const u8, *const [2]timespec, c_int) c_int;
        };
        const ts = [2]c.timespec{
            .{ .tv_sec = sec, .tv_nsec = nsec },
            .{ .tv_sec = sec, .tv_nsec = nsec },
        };
        if (c.utimensat(dir.handle, name_z, &ts, std.c.AT.SYMLINK_NOFOLLOW) != 0) {
            return error.TestUtimensatFailed;
        }
    }
}

test "workspace checkpoint exclusion index handles prefix pruning and punctuation ordering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = [_][]const u8{ "z/deep", "a-other", "a/b/c", "a", "a.ext", "b/sub", "b/sub-2" };
    var idx = try ExclusionIndex.init(a, &raw);
    try idx.add_dynamic(a, "dyn/dir");

    // "a/b/c" is pruned because "a" covers it; "a-other" and "a.ext" remain distinct.
    try std.testing.expect(idx.contains("a"));
    try std.testing.expect(idx.contains("a/file"));
    try std.testing.expect(idx.contains("a/b/c/d"));
    try std.testing.expect(idx.contains("a-other"));
    try std.testing.expect(idx.contains("a-other/file"));
    try std.testing.expect(idx.contains("a.ext"));
    try std.testing.expect(!idx.contains("a-another"));
    try std.testing.expect(idx.contains("b/sub/x"));
    try std.testing.expect(idx.contains("b/sub-2/x"));
    try std.testing.expect(!idx.contains("b/sub2/x"));
    try std.testing.expect(idx.contains("dyn/dir/file"));
    try std.testing.expect(!idx.contains("dyn/dir2/file"));

    // Byte-sorted excluded_path also handles '-' and '.' sorting before '/'.
    const sorted = [_][]const u8{ "a", "a-other", "a.ext", "b/sub", "z/deep" };
    try std.testing.expect(excluded_path(&sorted, "a/file"));
    try std.testing.expect(excluded_path(&sorted, "a-other/file"));
    try std.testing.expect(!excluded_path(&sorted, "a-another/file"));
    try std.testing.expect(excluded_path(&sorted, "foo/.git/config"));
}

test "workspace checkpoint cached capture reuses metadata with zero file body reads on unchanged tree" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.workspace.createDir(std.testing.io, "sub", io_mod.private_dir_permissions);
    try f.put("alpha.txt", "alpha contents");
    try f.put("sub/beta.bin", "\x00\x01\x02beta\xff");
    try f.workspace.symLink(std.testing.io, "alpha.txt", "link.txt", .{});

    // Advance the capture clock past initial file timestamps so they are not racily clean.
    test_clock_offset_ns = 10 * std.time.ns_per_s;
    defer test_clock_offset_ns = 0;

    var cache: ScanCache = .{};
    defer cache.deinit(a);

    var first_stats: ScanStats = .{};
    var first = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &first_stats);
    defer first.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), first_stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 0), first_stats.cache_hits);

    var second_stats: ScanStats = .{};
    var second = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &second_stats);
    defer second.deinit(a);
    try std.testing.expectEqualStrings(first.id, second.id);
    try std.testing.expectEqual(@as(usize, 0), second_stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 2), second_stats.cache_hits);

    var uncached = try capture(a, f.root, f.store, allow_all(f.root));
    defer uncached.deinit(a);
    try std.testing.expectEqualStrings(first.id, uncached.id);

    // Switching workspace or storage root invalidates the cache and forces full reads.
    var other = try Fixture.init();
    defer other.deinit();
    try other.put("other.txt", "other contents");
    var other_stats: ScanStats = .{};
    var other_ref = try capture_cached(a, other.root, other.store, allow_all(other.root), &cache, &other_stats);
    defer other_ref.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), other_stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 0), other_stats.cache_hits);
}

test "workspace checkpoint cached capture invalidates on same-size edits mode symlink hardlink and racily clean writes" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("same.txt", "hello");
    try f.put("mode.txt", "perms");
    try f.put("hl.txt", "shared");
    try f.put("racy.txt", "11111");
    try f.workspace.symLink(std.testing.io, "same.txt", "sym", .{});

    test_clock_offset_ns = 10 * std.time.ns_per_s;
    defer test_clock_offset_ns = 0;

    var cache: ScanCache = .{};
    defer cache.deinit(a);
    var ref1 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, null);
    defer ref1.deinit(a);

    // 1. Same-size edit with updated mtime invalidates only the edited file.
    const before_same = try f.workspace.statFile(std.testing.io, "same.txt", .{ .follow_symlinks = false });
    try f.put("same.txt", "world");
    try test_set_mtime_ns(f.workspace, "same.txt", before_same.mtime.nanoseconds + std.time.ns_per_s);
    var edit_stats: ScanStats = .{};
    var ref2 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &edit_stats);
    defer ref2.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, ref1.id, ref2.id));
    try std.testing.expectEqual(@as(usize, 1), edit_stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 3), edit_stats.cache_hits);

    // 2. Mode change invalidates cache entry and updates manifest mode.
    {
        var file = try f.workspace.openFile(std.testing.io, "mode.txt", .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, try permissions_from_mode(0o755));
    }
    var mode_stats: ScanStats = .{};
    var ref3 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &mode_stats);
    defer ref3.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, ref2.id, ref3.id));
    try std.testing.expectEqual(@as(usize, 1), mode_stats.regular_file_reads);

    // 3. Symlink target change updates manifest without trusting stale state.
    try f.workspace.deleteFile(std.testing.io, "sym");
    try f.workspace.symLink(std.testing.io, "mode.txt", "sym", .{});
    var ref4 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, null);
    defer ref4.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, ref3.id, ref4.id));

    // 4. Hard link excludes the file instead of reusing its cached digest.
    try test_hardlink(f.workspace, "hl.txt", "hl-alias.txt");
    var ref5 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, null);
    defer ref5.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, ref4.id, ref5.id));
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ctx = try Context.init(arena.allocator(), f.root, f.store, allow_all(f.root));
        defer ctx.deinit();
        const manifest = try load_manifest(arena.allocator(), ctx, ref5.id);
        try std.testing.expect(lookup(manifest, "hl.txt") == null);
        try std.testing.expect(lookup(manifest, "hl-alias.txt") == null);
        try std.testing.expect(excluded_path(manifest.excluded, "hl.txt"));
        try std.testing.expect(excluded_path(manifest.excluded, "hl-alias.txt"));
    }

    // 5. Racily clean same-size write (identical metadata, mtime == captured_at_ns)
    // forces a full re-read and produces the updated digest.
    try f.put("racy.txt", "22222");
    const racy_stat = try f.workspace.statFile(std.testing.io, "racy.txt", .{ .follow_symlinks = false });
    cache.entries.getPtr("racy.txt").?.* = .{
        .inode = racy_stat.inode,
        .size = racy_stat.size,
        .mtime = racy_stat.mtime,
        .ctime = racy_stat.ctime,
        .mode = try mode(racy_stat),
        .digest = hash("11111"),
    };
    cache.captured_at_ns = racy_stat.mtime.nanoseconds;
    var racy_stats: ScanStats = .{};
    var ref6 = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &racy_stats);
    defer ref6.deinit(a);
    try std.testing.expect(!std.mem.eql(u8, ref5.id, ref6.id));
    try std.testing.expect(racy_stats.regular_file_reads >= 1);
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ctx = try Context.init(arena.allocator(), f.root, f.store, allow_all(f.root));
        defer ctx.deinit();
        const manifest = try load_manifest(arena.allocator(), ctx, ref6.id);
        const entry = lookup(manifest, "racy.txt") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, &hash("22222"), &entry.digest);
    }
}

test "workspace checkpoint cached capture re-reads and republishes when stored blob is deleted" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("keep.txt", "keep me");
    try f.put("vanish.txt", "republish me");

    test_clock_offset_ns = 10 * std.time.ns_per_s;
    defer test_clock_offset_ns = 0;

    var cache: ScanCache = .{};
    defer cache.deinit(a);
    var first = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, null);
    defer first.deinit(a);

    // Delete only vanish.txt's blob from storage.
    const store = try io_mod.openDirAbsoluteNoFollow(f.store, .{ .iterate = true });
    defer store.close(std.testing.io);
    const blob_name = try artifact_name(a, "blob-", hash("republish me"));
    defer a.free(blob_name);
    try store.deleteFile(std.testing.io, blob_name);
    try std.testing.expect(!try storage_has_blob(f.store, "republish me"));

    var stats: ScanStats = .{};
    var second = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &stats);
    defer second.deinit(a);
    try std.testing.expectEqualStrings(first.id, second.id);
    try std.testing.expectEqual(@as(usize, 1), stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 1), stats.cache_hits);
    try std.testing.expect(try storage_has_blob(f.store, "republish me"));
}

test "workspace checkpoint cached capture still fails on policy read denial when all files are cached" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("public.txt", "public");
    try f.put("secret.txt", "top secret");

    test_clock_offset_ns = 10 * std.time.ns_per_s;
    defer test_clock_offset_ns = 0;

    var cache: ScanCache = .{};
    defer cache.deinit(a);
    var first = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, null);
    defer first.deinit(a);

    var deny_policy: RulePolicy = .{};
    deny_policy.set(&.{.{ .permission = "read", .pattern = "secret.txt" }});
    try std.testing.expectError(
        error.CheckpointPermissionDenied,
        capture_cached(a, f.root, f.store, deny_policy.policy(f.root), &cache, null),
    );
}

test "workspace checkpoint benchmark compares uncached and cached capture with many files and exclusions" {
    try test_tier.requireSlow();
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();

    // Create 2,000 tracked files across 20 directories and 250 ignored paths.
    const num_dirs: usize = 20;
    const files_per_dir: usize = 100;
    const num_ignored: usize = 250;

    var ignore_buf: std.Io.Writer.Allocating = .init(a);
    defer mem_utils.deinitWriter(&ignore_buf);
    for (0..num_ignored) |i| {
        try ignore_buf.writer.print("ignored-{d:0>3}/\n", .{i});
        var dir_name_buf: [32]u8 = undefined;
        const dir_name = try std.fmt.bufPrint(&dir_name_buf, "ignored-{d:0>3}", .{i});
        try f.workspace.createDir(std.testing.io, dir_name, io_mod.private_dir_permissions);
    }
    try f.put(".gitignore", ignore_buf.written());

    const payload = "0123456789abcdef" ** 256; // 4 KiB per file
    for (0..num_dirs) |d| {
        var dir_name_buf: [32]u8 = undefined;
        const dir_name = try std.fmt.bufPrint(&dir_name_buf, "pkg-{d:0>2}", .{d});
        try f.workspace.createDir(std.testing.io, dir_name, io_mod.private_dir_permissions);
        for (0..files_per_dir) |k| {
            var file_path_buf: [64]u8 = undefined;
            const file_path = try std.fmt.bufPrint(&file_path_buf, "pkg-{d:0>2}/file-{d:0>3}.txt", .{ d, k });
            try f.put(file_path, payload);
        }
    }

    test_clock_offset_ns = 10 * std.time.ns_per_s;
    defer test_clock_offset_ns = 0;

    var cache: ScanCache = .{};
    defer cache.deinit(a);

    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    var warm_stats: ScanStats = .{};
    var ref_warm = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &warm_stats);
    defer ref_warm.deinit(a);
    const t1 = std.Io.Timestamp.now(std.testing.io, .awake);

    var cached_stats: ScanStats = .{};
    var ref_cached = try capture_cached(a, f.root, f.store, allow_all(f.root), &cache, &cached_stats);
    defer ref_cached.deinit(a);
    const t2 = std.Io.Timestamp.now(std.testing.io, .awake);

    var uncached_stats: ScanStats = .{};
    var ref_uncached = try capture_cached(a, f.root, f.store, allow_all(f.root), null, &uncached_stats);
    defer ref_uncached.deinit(a);
    const t3 = std.Io.Timestamp.now(std.testing.io, .awake);

    const expected_files = num_dirs * files_per_dir + 1; // +1 for .gitignore
    try std.testing.expectEqualStrings(ref_uncached.id, ref_warm.id);
    try std.testing.expectEqualStrings(ref_uncached.id, ref_cached.id);
    try std.testing.expectEqual(expected_files, warm_stats.regular_file_reads);
    try std.testing.expectEqual(@as(usize, 0), cached_stats.regular_file_reads);
    try std.testing.expectEqual(expected_files, cached_stats.cache_hits);
    try std.testing.expectEqual(expected_files, uncached_stats.regular_file_reads);

    const uncached_ns = t3.nanoseconds - t2.nanoseconds;
    const cached_ns = t2.nanoseconds - t1.nanoseconds;
    _ = t0;
    try std.testing.expect(cached_ns < uncached_ns);
}
