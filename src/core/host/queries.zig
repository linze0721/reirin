//! Host-callable desktop queries (desktop protocol sections 4 and 8).
//! Returned JSON and blob chunks are caller-owned. Catalog inputs are borrowed
//! for the call; their owner must keep the generation stable while encoding.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const text_utils = @import("../shared/text_utils.zig");
const i18n = @import("../i18n/i18n.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const file_index = @import("../workspace/file_index.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const crew_snapshot = @import("../crew/snapshot.zig");
const drafts = @import("drafts.zig");
const prompt_completer = @import("../progress/prompt_completer.zig");
const side_agent = @import("../agent/side_agent.zig");
const types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const session_store = @import("../session/session_store.zig");
const session_tree = @import("../session/session_tree.zig");
const checkpoints = @import("../workspace/workspace_checkpoints.zig");
const checkpoint_policy = @import("../workspace/checkpoint_policy.zig");
const workspace_coordination = @import("../workspace/workspace_coordination.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const wire_limit: usize = 16 * 1024 * 1024;
// Leave room for JSON-RPC framing, offsets, and the blob id on both directions.
pub const max_chunk_b64: usize = (wire_limit - 1024) / 4 * 4;
pub const max_chunk_bytes: usize = max_chunk_b64 / 4 * 3;

pub const BlobChunk = struct {
    data_b64: []u8,
    eof: bool,

    pub fn deinit(self: *BlobChunk, alloc: Allocator) void {
        alloc.free(self.data_b64);
        self.* = undefined;
    }
};

pub const VerifiedBlob = struct {
    mime_type: []u8,
    bytes: []u8,

    pub fn deinit(self: *VerifiedBlob, alloc: Allocator) void {
        alloc.free(self.mime_type);
        alloc.free(self.bytes);
        self.* = undefined;
    }
};

pub const OwnerLifetime = enum { durable, process, until_park };

/// Entity identity is scoped by its session. Several entities in one session
/// may retain the same blob; persisted `owners` contains unique session ids.
pub const Owner = struct {
    session_id: []const u8,
    entity_id: []const u8,
    lifetime: OwnerLifetime = .durable,
};

/// A prepared replacement holds both old and desired references. Preparation
/// publishes additions before the caller renames its draft. An unresolved
/// token deliberately preserves their union rather than guessing that a rename
/// failed. The caller must resolve it and then deinit its allocation.
pub const OwnerUpdate = struct {
    store: *BlobStore,
    arena: std.heap.ArenaAllocator,
    owner: Owner,
    old_ids: []const []const u8,
    desired_ids: []const []const u8,
    held_ids: []const []const u8,
    active: bool = true,

    pub fn finish(self: *OwnerUpdate, connection_id: ?u64) !void {
        _ = connection_id;
        try self.store.resolveUpdate(self, .commit);
    }

    pub fn abort(self: *OwnerUpdate) !void {
        try self.store.resolveUpdate(self, .rollback);
    }

    pub fn preserve(self: *OwnerUpdate) void {
        self.store.resolveUpdate(self, .preserve) catch |err| {
            telemetry.log(.err, "host", .{}, "blob ownership cleanup failed err={s}", .{@errorName(err)});
        };
    }

    pub fn deinit(self: *OwnerUpdate) void {
        if (self.active) self.preserve();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Metadata and optional bytes remain valid until deinit. A byte view pins its
/// cache entry; an oversized view owns its own allocation outside the cache.
/// Either kind of borrow prevents last-owner cleanup from deleting its blob.
pub const BlobBorrow = struct {
    store: *BlobStore,
    ref: drafts.BlobRef,
    bytes: ?[]const u8 = null,
    cache_pinned: bool = false,
    owned_bytes: ?[]u8 = null,
    file: ?std.Io.File = null,

    /// Bounded reads use the retained authorized handle, without reacquiring
    /// the Store mutex. A streaming import may safely read another live borrow.
    pub fn readRange(self: *const BlobBorrow, offset: u64, output: []u8) !usize {
        if (offset > self.ref.size) return error.BlobOffsetInvalid;
        const count: usize = @intCast(@min(output.len, self.ref.size - offset));
        if (self.bytes) |bytes| {
            const start: usize = @intCast(offset);
            @memcpy(output[0..count], bytes[start..][0..count]);
        } else {
            if (try self.file.?.readPositionalAll(io_mod.getIo(), output[0..count], offset) != count) return error.BlobHashMismatch;
        }
        return count;
    }

    pub fn deinit(self: *BlobBorrow) void {
        const store = self.store;
        store.mutex.lockUncancelable(io_mod.getIo());
        defer store.mutex.unlock(io_mod.getIo());
        if (self.cache_pinned) store.cache.unpin(self.ref.blob_id);
        if (self.owned_bytes) |bytes| store.alloc.free(bytes);
        if (self.file) |file| file.close(io_mod.getIo());
        const blob = store.blobs.getPtr(self.ref.blob_id).?;
        std.debug.assert(blob.borrow_count != 0);
        blob.borrow_count -= 1;
        store.reclaimLocked(self.ref.blob_id) catch |err| {
            telemetry.log(.err, "host", .{}, "blob borrow cleanup failed err={s}", .{@errorName(err)});
        };
        self.* = undefined;
    }
};

/// Native completed data is disk-authoritative. Opening reads metadata only;
/// payloads are checked lazily and cached under a pinned 64 MiB LRU budget.
/// In-flight uploads retain memory under fixed per-connection byte leases.
/// init is the explicit memory-only backend used by restricted hosts/tests;
/// it cannot evict the only copy of a live completed payload.
pub const BlobStore = struct {
    const cache_mod = @import("blob_cache.zig");
    const leases_mod = @import("blob_leases.zig");

    const storage_schema: u32 = 2;
    const Schema = struct { version: u32, nonce: u64 };
    const Backing = struct { directory: io_mod.VerifiedDir, nonce: u64 };
    pub const OpenOptions = struct {
        cache_limit_bytes: usize = cache_mod.default_limit_bytes,
        session_exists_ctx: ?*anyopaque = null,
        session_exists: ?*const fn (?*anyopaque, []const u8) anyerror!bool = null,
        sessions_dir: ?[]const u8 = null,
        test_nonce: ?u64 = null,
    };

    const Profile = struct {
        home: []u8,
        storage_dir: []u8,
        options: OpenOptions,
    };

    alloc: Allocator,
    // Host publication may hold host.mutex before this mutex. BlobStore never
    // acquires host/registry locks; source and session-existence callbacks must
    // preserve that order. Activation is single-flight for direct import callers.
    mutex: std.Io.Mutex = .init,
    blobs: std.StringHashMapUnmanaged(Blob) = .empty,
    next_id: u64 = 1,
    nonce: ?u64 = null,
    directory: ?io_mod.VerifiedDir = null,
    profile: ?Profile = null,
    read_only: bool = false,
    cache: cache_mod.Cache,
    leases: leases_mod.LeaseTable,
    pending_updates: std.ArrayList(Owner) = .empty,

    const Fingerprint = struct {
        inode: std.Io.File.INode,
        size: u64,
        mtime: i96,
        ctime: i96,

        fn from(stat: std.Io.File.Stat) Fingerprint {
            return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds };
        }

        fn eql(a: Fingerprint, b: Fingerprint) bool {
            return a.inode == b.inode and a.size == b.size and a.mtime == b.mtime and a.ctime == b.ctime;
        }
    };

    const Blob = struct {
        mime_type: []u8,
        name: ?[]u8 = null,
        size: usize,
        digest: [Sha256.digest_length]u8,
        hash: Sha256 = Sha256.init(.{}),
        bytes: std.ArrayList(u8) = .empty,
        owners: std.ArrayList(Owner) = .empty,
        received: usize = 0,
        borrow_count: usize = 0,
        verified: bool = false,
        verified_file: ?Fingerprint = null,
        next_reclaim: ?[]const u8 = null,
        failed: bool = false,
        publication_error: ?anyerror = null,
        metadata_dirty: bool = false,

        fn deinit(self: *Blob, alloc: Allocator) void {
            alloc.free(self.mime_type);
            if (self.name) |name| alloc.free(name);
            self.bytes.deinit(alloc);
            for (self.owners.items) |owner| freeOwner(alloc, owner);
            self.owners.deinit(alloc);
        }
    };

    const Metadata = struct {
        mime_type: []const u8,
        name: ?[]const u8,
        size: u64,
        sha256: []const u8,
        owners: []const []const u8 = &.{},
        entities: []const Owner = &.{},
    };

    const LeaseRequest = struct { connection_id: u64, now_ms: i64 };
    const UpdateResolution = enum { commit, rollback, preserve };

    pub fn init(alloc: Allocator) BlobStore {
        return .{ .alloc = alloc, .cache = cache_mod.Cache.init(alloc, cache_mod.default_limit_bytes), .leases = leases_mod.LeaseTable.init(alloc) };
    }

    /// Retains native profile paths without opening or mutating durable state.
    /// Existing data is loaded read-only; only an actual mutation creates backing.
    pub fn initProfile(alloc: Allocator, home: []const u8, options: OpenOptions) !BlobStore {
        if (comptime host_target.is_wasm) return error.NotSupported;
        const owned_home = try alloc.dupe(u8, home);
        errdefer alloc.free(owned_home);
        const storage_dir = try std.fs.path.join(alloc, &.{ home, ".reirin", "daemon", "blobs" });
        errdefer alloc.free(storage_dir);
        var owned_options = options;
        if (options.sessions_dir) |path| owned_options.sessions_dir = try alloc.dupe(u8, path);
        var self = BlobStore.init(alloc);
        self.cache.limit = options.cache_limit_bytes;
        self.profile = .{ .home = owned_home, .storage_dir = storage_dir, .options = owned_options };
        self.read_only = true;
        return self;
    }

    fn adoptLoaded(self: *BlobStore, loaded: *BlobStore) void {
        std.debug.assert(self.blobs.count() == 0);
        std.mem.swap(@TypeOf(self.blobs), &self.blobs, &loaded.blobs);
        std.mem.swap(cache_mod.Cache, &self.cache, &loaded.cache);
        self.next_id = loaded.next_id;
        self.nonce = loaded.nonce;
        self.directory = loaded.directory;
        loaded.directory = null;
    }

    fn loadExistingLocked(self: *BlobStore) !void {
        if (comptime host_target.is_wasm) return;
        if (!self.read_only or self.directory != null) return;
        const profile = self.profile orelse return;
        // A provider-only profile may not yet have private state directories.
        // Missing backing is not a request to validate/chmod those ancestors.
        var probe = io_mod.openDirAbsoluteNoFollow(profile.storage_dir, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        probe.close(io_mod.getIo());
        var home = io_mod.openDirAbsoluteNoFollow(profile.home, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer home.close(io_mod.getIo());
        var state = io_mod.openExistingVerifiedPrivateDirFromDir(home, ".reirin") catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer state.close();
        var daemon = io_mod.openExistingVerifiedPrivateDirFromDir(state.dir, "daemon") catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer daemon.close();
        const directory = io_mod.openExistingVerifiedPrivateDirFromDir(daemon.dir, "blobs") catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var loaded = BlobStore.init(self.alloc);
        defer loaded.deinit();
        loaded.directory = directory;
        loaded.read_only = true;
        loaded.cache.limit = profile.options.cache_limit_bytes;
        loaded.nonce = try storageNonce(self.alloc, directory.dir) orelse return error.BlobStorageCorrupt;
        try loaded.loadIndex(profile.options, false);
        self.adoptLoaded(&loaded);
    }

    fn ensureWritableLocked(self: *BlobStore) !void {
        if (comptime host_target.is_wasm) return;
        if (!self.read_only) return;
        const profile = self.profile.?;
        var home = try io_mod.openDirAbsoluteNoFollow(profile.home, .{ .iterate = true });
        defer home.close(io_mod.getIo());
        var state = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home, ".reirin");
        defer state.close();
        var daemon = try io_mod.openOrCreateVerifiedPrivateDir(&state, "daemon");
        defer daemon.close();
        if (self.directory) |current| {
            // Preserve indexed strings, cache pins and outstanding borrows while
            // upgrading a cold read-only index to its same verified backing.
            var backing = try openStorage(self.alloc, daemon.dir, profile.storage_dir, profile.options);
            var transferred = false;
            defer if (!transferred) backing.directory.close();
            if (backing.nonce != self.nonce.? or (try current.dir.stat(io_mod.getIo())).inode != (try backing.directory.dir.stat(io_mod.getIo())).inode) return error.BlobStorageCorrupt;
            self.directory = backing.directory;
            errdefer self.directory = current;
            var iterator = self.blobs.iterator();
            while (iterator.next()) |entry| if (entry.value_ptr.metadata_dirty) {
                try self.persistMetadata(entry.key_ptr.*, entry.value_ptr);
                entry.value_ptr.metadata_dirty = false;
            };
            try self.persistCounter();
            try self.removeUnindexedLocked();
            var old = current;
            old.close();
            transferred = true;
        } else {
            var loaded = try BlobStore.open(self.alloc, profile.storage_dir, profile.options);
            defer loaded.deinit();
            self.adoptLoaded(&loaded);
        }
        self.read_only = false;
    }

    fn removeUnindexedLocked(self: *BlobStore) !void {
        var unused = std.StringHashMap(void).init(self.alloc);
        defer {
            var ids = unused.keyIterator();
            while (ids.next()) |id| self.alloc.free(id.*);
            unused.deinit();
        }
        var iterator = self.directory.?.dir.iterate();
        while (try iterator.next(io_mod.getIo())) |entry| {
            const metadata = std.mem.endsWith(u8, entry.name, ".json");
            if (!metadata and !std.mem.endsWith(u8, entry.name, ".bin")) continue;
            const id = entry.name[0 .. entry.name.len - @as(usize, if (metadata) 5 else 4)];
            _ = try self.blobNumber(id);
            if (self.blobs.contains(id) or unused.contains(id)) continue;
            const owned = try self.alloc.dupe(u8, id);
            errdefer self.alloc.free(owned);
            try unused.put(owned, {});
        }
        var ids = unused.keyIterator();
        while (ids.next()) |id| try self.deleteBacking(id.*);
    }

    /// Borrowed handle for a real spool write; memory-only stores return null.
    pub fn writableDirectory(self: *BlobStore) !?io_mod.VerifiedDir {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.ensureWritableLocked();
        return self.directory;
    }

    fn nativeIdCandidate(id: []const u8) bool {
        if (id.len < 23 or id.len > 38 or !std.mem.startsWith(u8, id, "blob-") or id[21] != '-') return false;
        const nonce = std.fmt.parseInt(u64, id[5..21], 16) catch return false;
        const number = std.fmt.parseInt(u64, id[22..], 16) catch return false;
        if (number == 0) return false;
        var buffer: [38]u8 = undefined;
        const canonical = std.fmt.bufPrint(&buffer, "blob-{x:0>16}-{x}", .{ nonce, number }) catch return false;
        return std.mem.eql(u8, canonical, id);
    }

    /// Probe only session ids named in blob ownership metadata, never enumerate
    /// the sessions tree. Missing-session repairs are persisted before cleanup.
    pub fn open(alloc: Allocator, storage_dir: []const u8, options: OpenOptions) !BlobStore {
        if (!std.fs.path.isAbsolute(storage_dir)) return error.InvalidParams;
        const parent = try io_mod.openDirAbsoluteNoFollow(std.fs.path.dirname(storage_dir) orelse return error.InvalidParams, .{ .iterate = true });
        defer parent.close(io_mod.getIo());
        var self = BlobStore.init(alloc);
        errdefer self.deinit();
        self.cache.limit = options.cache_limit_bytes;
        const backing = try openStorage(alloc, parent, storage_dir, options);
        self.directory = backing.directory;
        self.nonce = backing.nonce;
        try self.loadIndex(options, true);
        return self;
    }

    fn loadIndex(self: *BlobStore, options: OpenOptions, repair: bool) !void {
        const alloc = self.alloc;
        const counter_file: ?std.Io.File = io_mod.openExistingRegularFile(self.directory.?.dir, "next-id", .read_only) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (counter_file) |opened| {
            var file = opened;
            defer file.close(io_mod.getIo());
            const encoded = try io_mod.readFileToEnd(alloc, &file, 32);
            defer alloc.free(encoded);
            self.next_id = std.fmt.parseInt(u64, encoded, 16) catch return error.BlobStorageCorrupt;
            if (self.next_id == 0) return error.BlobStorageCorrupt;
        }
        var orphan_ids: std.ArrayList([]u8) = .empty;
        defer {
            for (orphan_ids.items) |id| alloc.free(id);
            orphan_ids.deinit(alloc);
        }
        var iterator = self.directory.?.dir.iterate();
        while (try iterator.next(io_mod.getIo())) |entry| {
            const metadata = std.mem.endsWith(u8, entry.name, ".json");
            if (!metadata and !std.mem.endsWith(u8, entry.name, ".bin")) continue;
            const id = entry.name[0 .. entry.name.len - @as(usize, if (metadata) 5 else 4)];
            const number = try self.blobNumber(id);
            if (number == std.math.maxInt(u64)) return error.BlobTooLarge;
            self.next_id = @max(self.next_id, number + 1);
            if (metadata) {
                try self.loadBlob(id, entry.name);
            } else {
                const owned_id = try alloc.dupe(u8, id);
                errdefer alloc.free(owned_id);
                try orphan_ids.append(alloc, owned_id);
            }
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var exists = std.StringHashMap(bool).init(arena.allocator());
        var blobs = self.blobs.iterator();
        while (blobs.next()) |entry| {
            const blob = entry.value_ptr;
            var changed = false;
            var index: usize = 0;
            while (index < blob.owners.items.len) {
                const owner = blob.owners.items[index];
                if (owner.lifetime == .process) {
                    freeOwner(alloc, blob.owners.orderedRemove(index));
                    changed = true;
                    continue;
                }
                const present = if (exists.get(owner.session_id)) |value| value else blk: {
                    const value = try sessionExists(options, owner.session_id);
                    try exists.put(try arena.allocator().dupe(u8, owner.session_id), value);
                    break :blk value;
                };
                if (present) {
                    index += 1;
                } else {
                    freeOwner(alloc, blob.owners.orderedRemove(index));
                    changed = true;
                }
            }
            if (changed and repair) try self.persistMetadata(entry.key_ptr.*, blob);
            blob.metadata_dirty = changed and !repair;
        }
        if (repair) {
            try self.persistCounter();
            for (orphan_ids.items) |id| if (!self.blobs.contains(id)) try self.deleteBacking(id);
        }
        try self.reclaimUnusedLocked();
    }

    fn openStorage(alloc: Allocator, parent: std.Io.Dir, storage_dir: []const u8, options: OpenOptions) !Backing {
        const name = std.fs.path.basename(storage_dir);
        const existing: ?std.Io.Dir = parent.openDir(io_mod.getIo(), name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |directory| {
            const supported = blk: {
                defer directory.close(io_mod.getIo());
                break :blk try storageNonce(alloc, directory);
            };
            if (supported) |nonce| return .{ .directory = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, name), .nonce = nonce };
            const archive_name = try std.fmt.allocPrint(alloc, "{s}.unsupported-{d}", .{ name, io_mod.milliTimestamp() });
            defer alloc.free(archive_name);
            try archiveDirectory(parent, name, archive_name);
            try io_mod.syncVerifiedDir(parent);
            const archive_path = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(storage_dir).?, archive_name });
            defer alloc.free(archive_path);
            const warning = try std.fmt.allocPrint(alloc, "warning: unsupported blob storage preserved at {s}; starting empty\n", .{archive_path});
            defer alloc.free(warning);
            try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), warning);
        }
        var random: [8]u8 = undefined;
        io_mod.getIo().random(&random);
        const random_nonce = std.mem.readInt(u64, &random, .little);
        const nonce = if (comptime @import("builtin").is_test) options.test_nonce orelse random_nonce else random_nonce;
        var directory = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, name);
        errdefer directory.close();
        const schema = try std.json.Stringify.valueAlloc(alloc, Schema{ .version = storage_schema, .nonce = nonce }, .{});
        defer alloc.free(schema);
        try io_mod.durableReplaceVerified(alloc, &directory, "schema", schema);
        return .{ .directory = directory, .nonce = nonce };
    }

    fn storageNonce(alloc: Allocator, directory: std.Io.Dir) !?u64 {
        var schema_file = io_mod.openExistingRegularFile(directory, "schema", .read_only) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer schema_file.close(io_mod.getIo());
        const encoded = io_mod.readFileToEnd(alloc, &schema_file, 256) catch |err| switch (err) {
            error.StreamTooLong => return null,
            else => return err,
        };
        defer alloc.free(encoded);
        const parsed = std.json.parseFromSlice(Schema, alloc, encoded, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        defer parsed.deinit();
        return if (parsed.value.version == storage_schema) parsed.value.nonce else null;
    }

    fn sessionExists(options: OpenOptions, session_id: []const u8) !bool {
        if (options.session_exists) |callback| return callback(options.session_exists_ctx, session_id);
        const root = options.sessions_dir orelse return true;
        const dir = io_mod.openDirAbsoluteNoFollow(root, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer dir.close(io_mod.getIo());
        const session = dir.openDir(io_mod.getIo(), session_id, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        session.close(io_mod.getIo());
        return true;
    }

    fn formatId(self: *const BlobStore, buffer: []u8, number: u64) ![]const u8 {
        return if (self.nonce) |nonce| std.fmt.bufPrint(buffer, "blob-{x:0>16}-{x}", .{ nonce, number }) else std.fmt.bufPrint(buffer, "blob-{x}", .{number});
    }

    fn allocateId(self: *const BlobStore) ![]u8 {
        return if (self.nonce) |nonce| std.fmt.allocPrint(self.alloc, "blob-{x:0>16}-{x}", .{ nonce, self.next_id }) else std.fmt.allocPrint(self.alloc, "blob-{x}", .{self.next_id});
    }

    fn blobNumber(self: *const BlobStore, id: []const u8) !u64 {
        if (!std.mem.startsWith(u8, id, "blob-") or id.len <= 5 or id.len > 38) return error.BlobStorageCorrupt;
        const separator = std.mem.lastIndexOfScalar(u8, id, '-') orelse return error.BlobStorageCorrupt;
        const number = std.fmt.parseInt(u64, id[separator + 1 ..], 16) catch return error.BlobStorageCorrupt;
        var canonical: [38]u8 = undefined;
        const expected = try self.formatId(&canonical, number);
        if (number == 0 or !std.mem.eql(u8, expected, id)) return error.BlobStorageCorrupt;
        return number;
    }

    fn loadBlob(self: *BlobStore, id: []const u8, metadata_name: []const u8) !void {
        var file = try io_mod.openExistingRegularFile(self.directory.?.dir, metadata_name, .read_only);
        defer file.close(io_mod.getIo());
        const encoded = try io_mod.readFileToEnd(self.alloc, &file, std.math.maxInt(usize));
        defer self.alloc.free(encoded);
        const parsed = try std.json.parseFromSlice(Metadata, self.alloc, encoded, .{});
        defer parsed.deinit();
        const metadata = parsed.value;
        validateDescription(metadata.mime_type, metadata.name) catch return error.BlobStorageCorrupt;
        const size = std.math.cast(usize, metadata.size) orelse return error.BlobTooLarge;
        _ = std.math.add(usize, size, 1) catch return error.BlobTooLarge;
        var digest: [Sha256.digest_length]u8 = undefined;
        if (metadata.sha256.len != digest.len * 2) return error.BlobStorageCorrupt;
        _ = std.fmt.hexToBytes(&digest, metadata.sha256) catch return error.BlobStorageCorrupt;
        var blob = Blob{ .mime_type = try self.alloc.dupe(u8, metadata.mime_type), .size = size, .digest = digest, .verified = true, .received = size };
        errdefer blob.deinit(self.alloc);
        if (metadata.name) |name| blob.name = try self.alloc.dupe(u8, name);
        for (metadata.entities) |owner| {
            validateOwner(owner) catch return error.BlobStorageCorrupt;
            if (hasOwner(&blob, owner)) return error.BlobStorageCorrupt;
            try addOwner(self.alloc, &blob, owner);
        }
        var unique = std.StringHashMap(void).init(self.alloc);
        defer unique.deinit();
        for (metadata.owners) |session_id| {
            @import("../session/session_layout.zig").validateSessionId(session_id) catch return error.BlobStorageCorrupt;
            const result = try unique.getOrPut(session_id);
            if (result.found_existing) return error.BlobStorageCorrupt;
        }
        for (blob.owners.items) |owner| if (!unique.contains(owner.session_id)) return error.BlobStorageCorrupt;
        for (metadata.owners) |session_id| {
            var found = false;
            for (blob.owners.items) |owner| if (std.mem.eql(u8, owner.session_id, session_id)) {
                found = true;
                break;
            };
            if (!found) return error.BlobStorageCorrupt;
        }
        const key = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(key);
        try self.blobs.putNoClobber(self.alloc, key, blob);
    }

    fn persistCounter(self: *BlobStore) !void {
        const directory = if (self.directory) |*value| value else return;
        var buffer: [16]u8 = undefined;
        try io_mod.durableReplaceVerified(self.alloc, directory, "next-id", try std.fmt.bufPrint(&buffer, "{x}", .{self.next_id}));
    }

    fn persistMetadata(self: *BlobStore, id: []const u8, blob: *const Blob) !void {
        const directory = if (self.directory) |*value| value else return;
        var unique = std.StringHashMap(void).init(self.alloc);
        defer unique.deinit();
        for (blob.owners.items) |owner| try unique.put(owner.session_id, {});
        const owners = try self.alloc.alloc([]const u8, unique.count());
        defer self.alloc.free(owners);
        var keys = unique.keyIterator();
        var index: usize = 0;
        while (keys.next()) |session_id| : (index += 1) owners[index] = session_id.*;
        const sha256 = std.fmt.bytesToHex(blob.digest, .lower);
        const encoded = try std.json.Stringify.valueAlloc(self.alloc, Metadata{ .mime_type = blob.mime_type, .name = blob.name, .size = blob.size, .sha256 = &sha256, .owners = owners, .entities = blob.owners.items }, .{});
        defer self.alloc.free(encoded);
        var name_buffer: [43]u8 = undefined;
        try io_mod.durableReplaceVerified(self.alloc, directory, try std.fmt.bufPrint(&name_buffer, "{s}.json", .{id}), encoded);
    }

    fn persistData(self: *BlobStore, id: []const u8, blob: *const Blob) !void {
        const directory = if (self.directory) |*value| value else return;
        var buffer: [42]u8 = undefined;
        try io_mod.durableReplaceVerified(self.alloc, directory, try std.fmt.bufPrint(&buffer, "{s}.bin", .{id}), blob.bytes.items);
    }

    fn deleteBacking(self: *BlobStore, id: []const u8) !void {
        const directory = if (self.directory) |*value| value else return;
        var buffer: [43]u8 = undefined;
        for ([_][]const u8{ ".json", ".bin" }) |suffix| {
            const name = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ id, suffix });
            directory.dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            // Metadata becomes durably unreachable before data is removed.
            try io_mod.syncVerifiedDir(directory.dir);
        }
    }

    pub fn deinit(self: *BlobStore) void {
        std.debug.assert(self.pending_updates.items.len == 0);
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            std.debug.assert(entry.value_ptr.borrow_count == 0);
            self.alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.alloc);
        }
        self.blobs.deinit(self.alloc);
        self.pending_updates.deinit(self.alloc);
        self.cache.deinit();
        self.leases.deinit();
        if (self.directory) |*directory| directory.close();
        if (self.profile) |profile| {
            self.alloc.free(profile.home);
            self.alloc.free(profile.storage_dir);
            if (profile.options.sessions_dir) |path| self.alloc.free(path);
        }
        self.* = undefined;
    }

    fn validateDescription(mime_type: []const u8, name: ?[]const u8) !void {
        if (mime_type.len == 0 or mime_type.len > 255 or !std.unicode.utf8ValidateSlice(mime_type)) return error.InvalidParams;
        if (name) |value| if (value.len > 4096 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidParams;
    }

    fn validateOwner(owner: Owner) !void {
        @import("../session/session_layout.zig").validateSessionId(owner.session_id) catch return error.InvalidParams;
        if (owner.entity_id.len == 0 or owner.entity_id.len > 4096 or !std.unicode.utf8ValidateSlice(owner.entity_id)) return error.InvalidParams;
    }

    fn ownerEqual(a: Owner, b: Owner) bool {
        return std.mem.eql(u8, a.session_id, b.session_id) and std.mem.eql(u8, a.entity_id, b.entity_id);
    }

    fn freeOwner(alloc: Allocator, owner: Owner) void {
        alloc.free(owner.session_id);
        alloc.free(owner.entity_id);
    }

    fn copyOwner(alloc: Allocator, owner: Owner) !Owner {
        const session_id = try alloc.dupe(u8, owner.session_id);
        errdefer alloc.free(session_id);
        return .{ .session_id = session_id, .entity_id = try alloc.dupe(u8, owner.entity_id), .lifetime = owner.lifetime };
    }

    fn hasOwner(blob: *const Blob, owner: Owner) bool {
        for (blob.owners.items) |existing| if (ownerEqual(existing, owner)) return true;
        return false;
    }

    fn addOwner(alloc: Allocator, blob: *Blob, owner: Owner) !void {
        const owned = try copyOwner(alloc, owner);
        errdefer freeOwner(alloc, owned);
        try blob.owners.append(alloc, owned);
    }

    fn removeOwner(alloc: Allocator, blob: *Blob, owner: Owner) void {
        for (blob.owners.items, 0..) |existing, index| if (ownerEqual(existing, owner)) {
            freeOwner(alloc, blob.owners.orderedRemove(index));
            return;
        };
    }

    fn containsId(ids: []const []const u8, id: []const u8) bool {
        for (ids) |existing| if (std.mem.eql(u8, existing, id)) return true;
        return false;
    }

    fn refFor(id: []const u8, blob: *const Blob) drafts.BlobRef {
        return .{ .blob_id = id, .mime_type = blob.mime_type, .size = blob.size, .name = blob.name };
    }

    fn checkedBlob(self: *BlobStore, id: []const u8) !*Blob {
        if (self.profile != null and self.directory == null and !nativeIdCandidate(id)) return error.BlobNotFound;
        try self.loadExistingLocked();
        const blob = self.blobs.getPtr(id) orelse return error.BlobNotFound;
        if (blob.failed) return error.BlobHashMismatch;
        if (blob.publication_error) |err| return err;
        if (!blob.verified) return error.BlobIncomplete;
        return blob;
    }

    /// Counts live upload reservations without opening backing or expiring
    /// download leases. The registry shares one connection budget across stores.
    pub fn unattachedUploadBytes(self: *BlobStore, connection_id: u64, now_ms: i64) u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.leases.connections.contains(connection_id)) return 0;
        var total: u64 = 0;
        var ids = self.blobs.keyIterator();
        while (ids.next()) |id| if (self.leases.getForConnection(connection_id, id.*)) |lease| {
            if (now_ms < lease.expires_at_ms) total += lease.declared_size;
        };
        return total;
    }

    /// PUT reserves declared bytes immediately; completion never refreshes TTL.
    pub fn put(self: *BlobStore, connection_id: u64, mime_type: []const u8, name: ?[]const u8, size: u64, sha256: []const u8) ![]const u8 {
        try validateDescription(mime_type, name);
        const byte_size = std.math.cast(usize, size) orelse return error.BlobTooLarge;
        _ = std.math.add(usize, byte_size, 1) catch return error.BlobTooLarge;
        var digest: [Sha256.digest_length]u8 = undefined;
        if (sha256.len != digest.len * 2) return error.InvalidParams;
        _ = std.fmt.hexToBytes(&digest, sha256) catch return error.InvalidParams;
        if (byte_size == 0) {
            var empty: [Sha256.digest_length]u8 = undefined;
            Sha256.hash("", &empty, .{});
            if (!std.mem.eql(u8, &empty, &digest)) return error.BlobHashMismatch;
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const now = io_mod.milliTimestamp();
        try self.expireLocked(now);
        return self.registerLocked(mime_type, name, byte_size, digest, null, null, .{ .connection_id = connection_id, .now_ms = now });
    }

    /// Consumes initial bytes on every path. Completed native bytes move into
    /// the cache without another whole-buffer copy, or are freed after sync.
    fn registerLocked(self: *BlobStore, mime_type: []const u8, name: ?[]const u8, size: usize, digest: [Sha256.digest_length]u8, initial_bytes: ?[]u8, owner: ?Owner, lease: ?LeaseRequest) ![]const u8 {
        var owned_bytes: std.ArrayList(u8) = if (initial_bytes) |bytes| .{ .items = bytes, .capacity = bytes.len } else .empty;
        defer owned_bytes.deinit(self.alloc);
        try self.ensureWritableLocked();
        if (self.next_id == std.math.maxInt(u64)) return error.BlobTooLarge;
        const id = try self.allocateId();
        errdefer self.alloc.free(id);
        self.next_id += 1;
        try self.persistCounter();
        if (lease) |request| try self.leases.reserve(request.connection_id, id, size, request.now_ms);
        errdefer self.leases.release(id);
        var blob = Blob{ .mime_type = try self.alloc.dupe(u8, mime_type), .size = size, .digest = digest, .verified = size == 0 or initial_bytes != null, .received = if (initial_bytes != null) size else 0 };
        errdefer blob.deinit(self.alloc);
        blob.bytes = owned_bytes;
        owned_bytes = .empty;
        if (name) |value| blob.name = try self.alloc.dupe(u8, value);
        if (owner) |value| try addOwner(self.alloc, &blob, value);
        try self.blobs.ensureUnusedCapacity(self.alloc, 1);
        // Published data has no index entry until the final insertion; a later
        // failure must not leave an orphan payload that only restart reclaims.
        // A fresh id names no prior file, and missing backing is not an error.
        errdefer self.deleteBacking(id) catch |err| {
            telemetry.log(.err, "host", .{}, "unregistered blob cleanup failed err={s}", .{@errorName(err)});
        };
        try self.persistData(id, &blob);
        if (blob.verified) try self.persistMetadata(id, &blob);
        if (blob.verified and self.directory != null) {
            const bytes = try blob.bytes.toOwnedSlice(self.alloc);
            if (!(self.cache.insert(id, bytes) catch false)) self.alloc.free(bytes);
        }
        self.blobs.putAssumeCapacityNoClobber(id, blob);
        return id;
    }

    pub fn chunk(self: *BlobStore, connection_id: u64, blob_id: []const u8, offset: u64, data_b64: []const u8) !void {
        if (data_b64.len > max_chunk_b64) return error.BlobTooLarge;
        const decoder = std.base64.standard.Decoder;
        const decoded_size = decoder.calcSizeForSlice(data_b64) catch return error.InvalidParams;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.expireLocked(io_mod.milliTimestamp());
        _ = self.leases.getForConnection(connection_id, blob_id) orelse return error.BlobNotFound;
        const blob = self.blobs.getPtr(blob_id) orelse return error.BlobNotFound;
        if (blob.failed) return error.BlobHashMismatch;
        if (blob.publication_error) |err| return err;
        if (blob.verified) return error.BlobAlreadyComplete;
        if (offset != blob.received) return error.BlobOffsetInvalid;
        if (decoded_size == 0 or decoded_size > blob.size - blob.received) return error.InvalidParams;
        // The declared-size lease already reserves this capacity. Allocate it
        // once, rather than grow/copy a whole upload or exceed its reservation.
        try blob.bytes.ensureTotalCapacityPrecise(self.alloc, blob.size);
        const decoded = blob.bytes.unusedCapacitySlice()[0..decoded_size];
        decoder.decode(decoded, data_b64) catch return error.InvalidParams;
        blob.hash.update(decoded);
        blob.bytes.items.len += decoded_size;
        blob.received += decoded_size;
        if (blob.received != blob.size) return;
        var actual: [Sha256.digest_length]u8 = undefined;
        blob.hash.final(&actual);
        if (!std.mem.eql(u8, &actual, &blob.digest)) {
            blob.failed = true;
            blob.bytes.deinit(self.alloc);
            blob.bytes = .empty;
            return error.BlobHashMismatch;
        }
        self.persistData(blob_id, blob) catch |err| {
            blob.publication_error = err;
            return err;
        };
        self.persistMetadata(blob_id, blob) catch |err| {
            blob.publication_error = err;
            return err;
        };
        blob.verified = true;
        if (self.directory != null) {
            const bytes = try blob.bytes.toOwnedSlice(self.alloc);
            if (!(self.cache.insert(blob_id, bytes) catch false)) self.alloc.free(bytes);
        }
    }

    fn openData(self: *BlobStore, id: []const u8) !std.Io.File {
        var buffer: [42]u8 = undefined;
        return io_mod.openExistingRegularFile(self.directory.?.dir, try std.fmt.bufPrint(&buffer, "{s}.bin", .{id}), .read_only) catch |err| switch (err) {
            error.FileNotFound => return error.BlobHashMismatch,
            else => return err,
        };
    }

    fn verifyFile(blob: *Blob, file: std.Io.File) !void {
        const before = Fingerprint.from(try file.stat(io_mod.getIo()));
        if (before.size != blob.size) return error.BlobHashMismatch;
        if (blob.verified_file) |previous| if (Fingerprint.eql(previous, before)) return;
        var hash = Sha256.init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var offset: usize = 0;
        while (offset < blob.size) {
            const count = @min(buffer.len, blob.size - offset);
            if (try file.readPositionalAll(io_mod.getIo(), buffer[0..count], offset) != count) return error.BlobHashMismatch;
            hash.update(buffer[0..count]);
            offset += count;
        }
        var extra: [1]u8 = undefined;
        if (try file.readPositional(io_mod.getIo(), &.{&extra}, offset) != 0) return error.BlobHashMismatch;
        var actual: [Sha256.digest_length]u8 = undefined;
        hash.final(&actual);
        if (!std.mem.eql(u8, &actual, &blob.digest) or !Fingerprint.eql(before, Fingerprint.from(try file.stat(io_mod.getIo())))) return error.BlobHashMismatch;
        blob.verified_file = before;
    }

    fn readWhole(self: *BlobStore, alloc: Allocator, id: []const u8, blob: *Blob) ![]u8 {
        if (self.directory == null) return alloc.dupe(u8, blob.bytes.items);
        const file = try self.openData(id);
        defer file.close(io_mod.getIo());
        const before = Fingerprint.from(try file.stat(io_mod.getIo()));
        if (before.size != blob.size) return error.BlobHashMismatch;
        const bytes = try alloc.alloc(u8, blob.size);
        errdefer alloc.free(bytes);
        if (try file.readPositionalAll(io_mod.getIo(), bytes, 0) != bytes.len) return error.BlobHashMismatch;
        var actual: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &actual, .{});
        if (!std.mem.eql(u8, &actual, &blob.digest) or !Fingerprint.eql(before, Fingerprint.from(try file.stat(io_mod.getIo())))) return error.BlobHashMismatch;
        blob.verified_file = before;
        return bytes;
    }

    pub fn get(self: *BlobStore, alloc: Allocator, blob_id: []const u8, offset: u64, length: u64) !BlobChunk {
        if (length > max_chunk_bytes) return error.BlobTooLarge;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.getLocked(alloc, blob_id, offset, length);
    }

    fn getLocked(self: *BlobStore, alloc: Allocator, blob_id: []const u8, offset: u64, length: u64) !BlobChunk {
        const blob = try self.checkedBlob(blob_id);
        if (offset > blob.size) return error.BlobOffsetInvalid;
        const start: usize = @intCast(offset);
        const count: usize = @intCast(@min(length, blob.size - start));
        const encoder = std.base64.standard.Encoder;
        const encoded = try alloc.alloc(u8, encoder.calcSize(count));
        errdefer alloc.free(encoded);
        if (self.cache.pin(blob_id)) |view| {
            defer self.cache.unpin(blob_id);
            _ = encoder.encode(encoded, view.bytes[start..][0..count]);
        } else if (self.directory == null) {
            _ = encoder.encode(encoded, blob.bytes.items[start..][0..count]);
        } else if (blob.size <= self.cache.limit) {
            const bytes = try self.readWhole(self.alloc, blob_id, blob);
            var transferred = false;
            defer if (!transferred) self.alloc.free(bytes);
            _ = encoder.encode(encoded, bytes[start..][0..count]);
            transferred = self.cache.insert(blob_id, bytes) catch false;
        } else {
            const file = try self.openData(blob_id);
            defer file.close(io_mod.getIo());
            try verifyFile(blob, file);
            // A multiple of three avoids padding between encoded segments.
            var buffer: [48 * 1024]u8 = undefined;
            var consumed: usize = 0;
            var written: usize = 0;
            while (consumed < count) {
                const size = @min(buffer.len, count - consumed);
                if (try file.readPositionalAll(io_mod.getIo(), buffer[0..size], start + consumed) != size) return error.BlobHashMismatch;
                const encoded_size = encoder.calcSize(size);
                _ = encoder.encode(encoded[written..][0..encoded_size], buffer[0..size]);
                consumed += size;
                written += encoded_size;
            }
        }
        return .{ .data_b64 = encoded, .eof = start + count == blob.size };
    }

    pub fn getVerified(self: *BlobStore, alloc: Allocator, blob_id: []const u8) !VerifiedBlob {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const blob = try self.checkedBlob(blob_id);
        const mime_type = try alloc.dupe(u8, blob.mime_type);
        errdefer alloc.free(mime_type);
        const bytes = if (self.cache.pin(blob_id)) |view| blk: {
            defer self.cache.unpin(blob_id);
            break :blk try alloc.dupe(u8, view.bytes);
        } else try self.readWhole(alloc, blob_id, blob);
        return .{ .mime_type = mime_type, .bytes = bytes };
    }

    pub fn borrow(self: *BlobStore, blob_id: []const u8) !BlobBorrow {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.borrowLocked(blob_id);
    }

    /// Single-blob entity lookup is exact and version-safe. Multi-blob draft
    /// entities are not resolved by choosing an arbitrary latest payload.
    pub fn borrowForOwner(self: *BlobStore, owner: Owner) !BlobBorrow {
        try validateOwner(owner);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.loadExistingLocked();
        var found: ?[]const u8 = null;
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            if (!hasOwner(entry.value_ptr, owner)) continue;
            if (found != null) return error.InvalidParams;
            found = entry.key_ptr.*;
        }
        return self.borrowLocked(found orelse return error.BlobNotFound);
    }

    fn borrowLocked(self: *BlobStore, blob_id: []const u8) !BlobBorrow {
        const blob = try self.checkedBlob(blob_id);
        var result = BlobBorrow{ .store = self, .ref = refFor(self.blobs.getEntry(blob_id).?.key_ptr.*, blob) };
        if (self.cache.pin(blob_id)) |view| {
            result.bytes = view.bytes;
            result.cache_pinned = true;
        } else if (self.directory == null) {
            result.bytes = blob.bytes.items;
        } else {
            const file = try self.openData(blob_id);
            errdefer file.close(io_mod.getIo());
            try verifyFile(blob, file);
            result.file = file;
        }
        blob.borrow_count += 1;
        return result;
    }

    pub fn borrowBytes(self: *BlobStore, blob_id: []const u8) !BlobBorrow {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const blob = try self.checkedBlob(blob_id);
        var result = BlobBorrow{ .store = self, .ref = refFor(self.blobs.getEntry(blob_id).?.key_ptr.*, blob) };
        if (self.cache.pin(blob_id)) |view| {
            result.bytes = view.bytes;
            result.cache_pinned = true;
        } else if (self.directory == null) {
            result.bytes = blob.bytes.items;
        } else {
            const bytes = try self.readWhole(self.alloc, blob_id, blob);
            if (self.cache.insert(blob_id, bytes) catch false) {
                result.bytes = self.cache.pin(blob_id).?.bytes;
                result.cache_pinned = true;
            } else {
                result.bytes = bytes;
                result.owned_bytes = bytes;
            }
        }
        blob.borrow_count += 1;
        return result;
    }

    pub fn importImage(self: *BlobStore, mime_type: []const u8, name: ?[]const u8, bytes: []const u8) !drafts.BlobRef {
        if (!std.mem.startsWith(u8, mime_type, "image/") or mime_type.len == "image/".len) return error.InvalidParams;
        try validateDescription(mime_type, name);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        const owned = try self.alloc.dupe(u8, bytes);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = try self.registerLocked(mime_type, name, bytes.len, digest, owned, null, .{ .connection_id = 0, .now_ms = io_mod.milliTimestamp() });
        return refFor(id, self.blobs.getPtr(id).?);
    }

    const Source = union(enum) {
        bytes: []const u8,
        owned_bytes: struct { bytes: *std.ArrayList(u8), allocator: Allocator },
        reader: struct {
            size: ?u64,
            ctx: ?*anyopaque,
            read: *const fn (?*anyopaque, u64, []u8) anyerror!usize,
        },
    };

    fn sourceFileRead(ctx: ?*anyopaque, offset: u64, output: []u8) anyerror!usize {
        const file: *std.Io.File = @ptrCast(@alignCast(ctx.?));
        return file.readPositional(io_mod.getIo(), &.{output}, offset);
    }

    fn openImportFile(path: []const u8) !std.Io.File {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidParams;
        const parent = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), std.fs.path.dirname(path) orelse return error.InvalidParams, .{});
        defer parent.close(io_mod.getIo());
        return io_mod.openExistingRegularFile(parent, std.fs.path.basename(path), .read_only);
    }

    /// Imports exactly the finalized trace file through the common owner engine.
    /// Native imports stream source bytes once into private durable backing;
    /// memory-only imports retain the one allocation containing those bytes.
    pub fn importFileForSession(self: *BlobStore, session_id: []const u8, mime_type: []const u8, name: ?[]const u8, path: []const u8) !drafts.BlobRef {
        @import("../session/session_layout.zig").validateSessionId(session_id) catch return error.InvalidParams;
        var file = try openImportFile(path);
        defer file.close(io_mod.getIo());
        const size = (try file.stat(io_mod.getIo())).size;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.ensureWritableLocked();
        var entity_buffer: [64]u8 = undefined;
        var id_buffer: [38]u8 = undefined;
        const entity_id = try std.fmt.bufPrint(&entity_buffer, "trace:{s}", .{try self.formatId(&id_buffer, self.next_id)});
        const id = try self.storeSourceLocked(.{ .session_id = session_id, .entity_id = entity_id, .lifetime = .until_park }, null, mime_type, name, .{ .reader = .{ .size = size, .ctx = &file, .read = sourceFileRead } });
        return refFor(id, self.blobs.getPtr(id).?);
    }

    /// Trusted generated snapshot paths use download leases, not PUT quotas.
    /// The caller still owns and removes its source temporary file.
    pub fn importFileForConnection(self: *BlobStore, connection_id: u64, mime_type: []const u8, name: ?[]const u8, path: []const u8) !drafts.BlobRef {
        var file = try openImportFile(path);
        defer file.close(io_mod.getIo());
        const size = (try file.stat(io_mod.getIo())).size;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = try self.storeSourceLocked(null, connection_id, mime_type, name, .{ .reader = .{ .size = size, .ctx = &file, .read = sourceFileRead } });
        return refFor(id, self.blobs.getPtr(id).?);
    }

    /// Generated memory-only deliveries transfer their allocation when the
    /// allocator matches; otherwise the store takes its own necessary copy.
    /// The caller still owns any bytes left in the list after an error.
    pub fn importOwnedBytesForConnection(self: *BlobStore, connection_id: u64, mime_type: []const u8, name: ?[]const u8, bytes: *std.ArrayList(u8), allocator: Allocator) !drafts.BlobRef {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = try self.storeSourceLocked(null, connection_id, mime_type, name, .{ .owned_bytes = .{ .bytes = bytes, .allocator = allocator } });
        return refFor(id, self.blobs.getPtr(id).?);
    }

    pub fn importBytesForOwner(self: *BlobStore, owner: Owner, mime_type: []const u8, name: ?[]const u8, bytes: []const u8) !drafts.BlobRef {
        try validateOwner(owner);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = try self.storeSourceLocked(owner, null, mime_type, name, .{ .bytes = bytes });
        try self.replaceImportedOwnerLocked(owner, id);
        return refFor(id, self.blobs.getPtr(id).?);
    }

    /// An authenticated reader is consumed sequentially, once through EOF.
    /// A null size supports ANSI-stripped output and decoded replay frames.
    pub fn importReaderForOwner(self: *BlobStore, owner: Owner, mime_type: []const u8, name: ?[]const u8, size: ?u64, reader_ctx: ?*anyopaque, read_fn: *const fn (?*anyopaque, u64, []u8) anyerror!usize) !drafts.BlobRef {
        try validateOwner(owner);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = try self.storeSourceLocked(owner, null, mime_type, name, .{ .reader = .{ .size = size, .ctx = reader_ctx, .read = read_fn } });
        try self.replaceImportedOwnerLocked(owner, id);
        return refFor(id, self.blobs.getPtr(id).?);
    }

    /// Preserve the caller's authorized open handle; never reopen its path.
    pub fn importOpenFileForOwner(self: *BlobStore, owner: Owner, mime_type: []const u8, name: ?[]const u8, file: std.Io.File) !drafts.BlobRef {
        var source = file;
        return self.importReaderForOwner(owner, mime_type, name, (try source.stat(io_mod.getIo())).size, &source, sourceFileRead);
    }

    fn matchingOwnerBlob(self: *BlobStore, owner: Owner, mime_type: []const u8, size: usize, digest: *const [Sha256.digest_length]u8) ?[]const u8 {
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            const blob = entry.value_ptr;
            if (blob.verified and !blob.failed and blob.publication_error == null and blob.size == size and std.mem.eql(u8, blob.mime_type, mime_type) and std.mem.eql(u8, &blob.digest, digest) and hasOwner(blob, owner)) return entry.key_ptr.*;
        }
        return null;
    }

    fn storeSourceLocked(self: *BlobStore, owner: ?Owner, connection_id: ?u64, mime_type: []const u8, name: ?[]const u8, source: Source) ![]const u8 {
        try validateDescription(mime_type, name);
        const declared: ?usize = switch (source) {
            .bytes => |bytes| bytes.len,
            .owned_bytes => |owned| owned.bytes.items.len,
            .reader => |reader| if (reader.size) |size| std.math.cast(usize, size) orelse return error.BlobTooLarge else null,
        };
        if (declared) |size| _ = std.math.add(usize, size, 1) catch return error.BlobTooLarge;
        try self.ensureWritableLocked();
        var digest: [Sha256.digest_length]u8 = undefined;
        if (source == .bytes) {
            Sha256.hash(source.bytes, &digest, .{});
            if (owner) |entity| if (self.matchingOwnerBlob(entity, mime_type, source.bytes.len, &digest)) |id| return id;
        }
        if (self.next_id == std.math.maxInt(u64)) return error.BlobTooLarge;
        const id = try self.allocateId();
        errdefer self.alloc.free(id);
        self.next_id += 1;
        try self.persistCounter();
        var blob = Blob{ .mime_type = try self.alloc.dupe(u8, mime_type), .size = 0, .digest = undefined, .verified = true };
        errdefer blob.deinit(self.alloc);
        if (name) |value| blob.name = try self.alloc.dupe(u8, value);
        try self.blobs.ensureUnusedCapacity(self.alloc, 1);
        var backing: ?std.Io.File = null;
        defer if (backing) |file| file.close(io_mod.getIo());
        if (self.directory) |*directory| {
            var name_buffer: [64]u8 = undefined;
            backing = try directory.dir.createFile(io_mod.getIo(), try std.fmt.bufPrint(&name_buffer, "{s}.bin", .{id}), .{ .exclusive = true, .permissions = io_mod.private_file_permissions, .resolve_beneath = true });
        }
        errdefer {
            if (backing) |file| {
                file.close(io_mod.getIo());
                backing = null;
            }
            self.deleteBacking(id) catch |err| {
                telemetry.log(.err, "host", .{}, "unpublished blob cleanup failed err={s}", .{@errorName(err)});
            };
        }
        switch (source) {
            .bytes => |bytes| {
                if (backing) |file| {
                    try file.writeStreamingAll(io_mod.getIo(), bytes);
                } else {
                    const owned = try self.alloc.dupe(u8, bytes);
                    blob.bytes = .{ .items = owned, .capacity = owned.len };
                }
                blob.size = bytes.len;
                blob.digest = digest;
            },
            .owned_bytes => |owned| {
                const bytes = owned.bytes.items;
                blob.size = bytes.len;
                Sha256.hash(bytes, &blob.digest, .{});
                if (backing) |file| {
                    try file.writeStreamingAll(io_mod.getIo(), bytes);
                    owned.bytes.deinit(owned.allocator);
                } else if (owned.allocator.ptr == self.alloc.ptr and owned.allocator.vtable == self.alloc.vtable) {
                    blob.bytes = owned.bytes.*;
                } else {
                    const copied = try self.alloc.dupe(u8, bytes);
                    blob.bytes = .{ .items = copied, .capacity = copied.len };
                    owned.bytes.deinit(owned.allocator);
                }
                owned.bytes.* = .empty;
            },
            .reader => |reader| {
                var hash = Sha256.init(.{});
                var buffer: [64 * 1024]u8 = undefined;
                if (backing == null) if (declared) |size| try blob.bytes.ensureTotalCapacityPrecise(self.alloc, size);
                while (true) {
                    const at_end = if (declared) |size| blob.size == size else false;
                    const count = if (at_end) @as(usize, 1) else if (declared) |size| @min(buffer.len, size - blob.size) else buffer.len;
                    const output = if (backing == null and !at_end) blk: {
                        try blob.bytes.ensureUnusedCapacity(self.alloc, count);
                        break :blk blob.bytes.unusedCapacitySlice()[0..count];
                    } else buffer[0..count];
                    const read_count = try reader.read(reader.ctx, blob.size, output);
                    if (read_count > count) return error.InvalidParams;
                    if (read_count == 0) {
                        if (declared) |size| if (blob.size != size) return error.EndOfStream;
                        break;
                    }
                    if (at_end) return error.BlobTooLarge;
                    const next_size = std.math.add(usize, blob.size, read_count) catch return error.BlobTooLarge;
                    _ = std.math.add(usize, next_size, 1) catch return error.BlobTooLarge;
                    const bytes = output[0..read_count];
                    hash.update(bytes);
                    if (backing) |file| try file.writeStreamingAll(io_mod.getIo(), bytes) else blob.bytes.items.len += read_count;
                    blob.size = next_size;
                }
                hash.final(&blob.digest);
            },
        }
        blob.received = blob.size;
        if (backing) |file| try io_mod.syncFile(file);
        if (owner) |entity| {
            if (source == .reader) if (self.matchingOwnerBlob(entity, mime_type, blob.size, &blob.digest)) |existing| {
                if (backing) |file| {
                    file.close(io_mod.getIo());
                    backing = null;
                }
                try self.deleteBacking(id);
                blob.deinit(self.alloc);
                self.alloc.free(id);
                return existing;
            };
            try addOwner(self.alloc, &blob, entity);
        }
        if (connection_id) |connection| try self.leases.reserveDownload(connection, id, io_mod.milliTimestamp());
        errdefer self.leases.release(id);
        try self.persistMetadata(id, &blob);
        self.blobs.putAssumeCapacityNoClobber(id, blob);
        return id;
    }

    fn replaceImportedOwnerLocked(self: *BlobStore, owner: Owner, id: []const u8) !void {
        var owner_update = try self.prepareOwnerLocked(owner, &.{refFor(id, self.blobs.getPtr(id).?)});
        defer owner_update.arena.deinit();
        self.resolveUpdateLocked(&owner_update, .commit) catch |err| {
            self.resolveUpdateLocked(&owner_update, .preserve) catch |cleanup_err| {
                telemetry.log(.err, "host", .{}, "blob import ownership cleanup failed err={s}", .{@errorName(cleanup_err)});
            };
            return err;
        };
    }

    pub fn grantConnectionLease(self: *BlobStore, blob_id: []const u8, connection_id: u64) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = try self.checkedBlob(blob_id);
        if (self.leases.getDownload(connection_id, blob_id) != null) return;
        try self.ensureWritableLocked();
        try self.leases.reserveDownload(connection_id, blob_id, io_mod.milliTimestamp());
    }

    /// A connection reads a blob through its own upload or download lease, or
    /// through an owner entity of a session it is attached to. Every other id
    /// is indistinguishable from a missing blob, so counters are not an oracle.
    /// Only download-kind leases finish at EOF; uploaded images remain leased
    /// through preview GET until their draft attachment actually commits.
    pub fn getForConnection(self: *BlobStore, alloc: Allocator, connection_id: u64, attached_sessions: []const []const u8, blob_id: []const u8, offset: u64, length: u64) !BlobChunk {
        if (length > max_chunk_bytes) return error.BlobTooLarge;
        try self.maintenance();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.profile != null and self.directory == null and !nativeIdCandidate(blob_id)) return error.BlobNotFound;
        try self.loadExistingLocked();
        const blob = self.blobs.getPtr(blob_id) orelse return error.BlobNotFound;
        const leased = self.leases.getForConnection(connection_id, blob_id) != null or self.leases.getDownload(connection_id, blob_id) != null;
        if (!leased and !ownedBySession(blob, attached_sessions)) return error.BlobNotFound;
        var chunk_result = try self.getLocked(alloc, blob_id, offset, length);
        errdefer chunk_result.deinit(alloc);
        if (chunk_result.eof and self.leases.getDownload(connection_id, blob_id) != null) {
            self.leases.releaseDownload(connection_id, blob_id);
            try self.reclaimLocked(blob_id);
        }
        return chunk_result;
    }

    fn ownedBySession(blob: *const Blob, session_ids: []const []const u8) bool {
        for (blob.owners.items) |owner| {
            for (session_ids) |session_id| if (std.mem.eql(u8, owner.session_id, session_id)) return true;
        }
        return false;
    }

    /// Roll back one unpublished snapshot delivery without disturbing upload
    /// reservations or other viewers of the same blob.
    pub fn releaseDownloadForConnection(self: *BlobStore, connection_id: u64, blob_id: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.leases.releaseDownload(connection_id, blob_id);
        try self.reclaimLocked(blob_id);
    }

    pub fn prepareOwner(self: *BlobStore, owner: Owner, desired: []const drafts.BlobRef) !OwnerUpdate {
        try validateOwner(owner);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.prepareOwnerLocked(owner, desired);
    }

    fn prepareOwnerLocked(self: *BlobStore, owner: Owner, desired: []const drafts.BlobRef) !OwnerUpdate {
        for (self.pending_updates.items) |pending| if (ownerEqual(pending, owner)) return error.InvalidParams;
        if (desired.len != 0) {
            try self.ensureWritableLocked();
        } else {
            try self.loadExistingLocked();
            var existing = self.blobs.valueIterator();
            while (existing.next()) |blob| if (hasOwner(blob, owner)) {
                try self.ensureWritableLocked();
                break;
            };
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        var old: std.ArrayList([]const u8) = .empty;
        var wanted: std.ArrayList([]const u8) = .empty;
        var held: std.ArrayList([]const u8) = .empty;
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| if (hasOwner(entry.value_ptr, owner)) {
            const id = try alloc.dupe(u8, entry.key_ptr.*);
            try old.append(alloc, id);
            try held.append(alloc, id);
        };
        for (desired) |ref| {
            const blob = try self.checkedBlob(ref.blob_id);
            if (!std.mem.eql(u8, ref.mime_type, blob.mime_type) or ref.size != blob.size or !optionalEqual(ref.name, blob.name)) return error.InvalidParams;
            if (containsId(wanted.items, ref.blob_id)) continue;
            const id = try alloc.dupe(u8, ref.blob_id);
            try wanted.append(alloc, id);
            if (!containsId(held.items, id)) try held.append(alloc, id);
        }
        const owned_owner = try copyOwner(alloc, owner);
        try self.pending_updates.append(self.alloc, owned_owner);
        for (held.items) |id| self.blobs.getPtr(id).?.borrow_count += 1;
        var update = OwnerUpdate{ .store = self, .arena = arena, .owner = owned_owner, .old_ids = old.items, .desired_ids = wanted.items, .held_ids = held.items };
        errdefer {
            self.resolveUpdateLocked(&update, .rollback) catch {
                self.resolveUpdateLocked(&update, .preserve) catch {};
            };
        }
        for (wanted.items) |id| {
            const blob = self.blobs.getPtr(id).?;
            if (!hasOwner(blob, owner)) {
                try addOwner(self.alloc, blob, owner);
                try self.persistMetadata(id, blob);
            }
        }
        return update;
    }

    fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
        if (a) |left| return if (b) |right| std.mem.eql(u8, left, right) else false;
        return b == null;
    }

    fn resolveUpdate(self: *BlobStore, update: *OwnerUpdate, resolution: UpdateResolution) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.resolveUpdateLocked(update, resolution);
    }

    fn resolveUpdateLocked(self: *BlobStore, update: *OwnerUpdate, resolution: UpdateResolution) !void {
        if (!update.active) return;
        if (resolution != .preserve) {
            const drop = if (resolution == .commit) update.old_ids else update.desired_ids;
            const keep = if (resolution == .commit) update.desired_ids else update.old_ids;
            for (drop) |id| {
                if (containsId(keep, id)) continue;
                const blob = self.blobs.getPtr(id).?;
                if (!hasOwner(blob, update.owner)) continue;
                removeOwner(self.alloc, blob, update.owner);
                self.persistMetadata(id, blob) catch |err| {
                    // A failed/uncertain metadata replacement must retain the
                    // old reference in memory and on any subsequent repair.
                    try addOwner(self.alloc, blob, update.owner);
                    return err;
                };
            }
            if (resolution == .commit) for (update.desired_ids) |id| self.leases.releaseUploads(id);
        }
        for (self.pending_updates.items, 0..) |pending, index| if (ownerEqual(pending, update.owner)) {
            _ = self.pending_updates.orderedRemove(index);
            break;
        };
        update.active = false;
        for (update.held_ids) |id| {
            const blob = self.blobs.getPtr(id).?;
            std.debug.assert(blob.borrow_count != 0);
            blob.borrow_count -= 1;
        }
        var cleanup_error: ?anyerror = null;
        for (update.held_ids) |id| self.reclaimLocked(id) catch |err| {
            if (cleanup_error == null) cleanup_error = err;
        };
        if (cleanup_error) |err| return err;
    }

    pub fn releaseOwner(self: *BlobStore, owner: Owner) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.loadExistingLocked();
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            const blob = entry.value_ptr;
            if (!hasOwner(blob, owner)) continue;
            try self.ensureWritableLocked();
            removeOwner(self.alloc, blob, owner);
            // Process refs are prepared durably, but an infallible Snapshot
            // destructor cannot allocate a metadata replacement. While another
            // owner remains, on-disk process refs are a superset of live refs
            // until the next ordinary rewrite or reopen (which reaps all
            // process refs). Last-ref metadata/data deletion is allocation-free.
            if (owner.lifetime != .process) self.persistMetadata(entry.key_ptr.*, blob) catch |err| {
                try addOwner(self.alloc, blob, owner);
                return err;
            };
        }
        try self.reclaimUnusedLocked();
    }

    pub fn releaseSession(self: *BlobStore, session_id: []const u8) !void {
        try self.releaseSessionOwners(session_id, false);
    }

    pub fn parkSession(self: *BlobStore, session_id: []const u8) !void {
        try self.releaseSessionOwners(session_id, true);
    }

    fn releaseSessionOwners(self: *BlobStore, session_id: []const u8, park: bool) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.loadExistingLocked();
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            const blob = entry.value_ptr;
            var belongs = false;
            var changed = false;
            var index: usize = 0;
            while (index < blob.owners.items.len) {
                const owner = blob.owners.items[index];
                if (!std.mem.eql(u8, owner.session_id, session_id)) {
                    index += 1;
                    continue;
                }
                belongs = true;
                if (park and owner.lifetime != .until_park) {
                    index += 1;
                    continue;
                }
                try self.ensureWritableLocked();
                freeOwner(self.alloc, blob.owners.orderedRemove(index));
                changed = true;
            }
            if (changed) try self.persistMetadata(entry.key_ptr.*, blob);
            if (belongs) _ = try self.cache.remove(entry.key_ptr.*);
        }
        try self.reclaimUnusedLocked();
    }

    pub fn maintenance(self: *BlobStore) !void {
        try self.maintenanceAt(io_mod.milliTimestamp());
    }

    pub fn maintenanceAt(self: *BlobStore, now_ms: i64) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.expireLocked(now_ms);
        try self.reclaimUnusedLocked();
    }

    fn expireLocked(self: *BlobStore, now_ms: i64) !void {
        const expired = try self.leases.takeExpired(self.alloc, now_ms);
        defer {
            for (expired) |*lease| lease.deinit(self.alloc);
            self.alloc.free(expired);
        }
        var cleanup_error: ?anyerror = null;
        for (expired) |lease| self.reclaimLocked(lease.blob_id) catch |err| {
            if (cleanup_error == null) cleanup_error = err;
        };
        if (cleanup_error) |err| return err;
    }

    pub fn closeConnection(self: *BlobStore, connection_id: u64) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const closed = try self.leases.takeConnection(self.alloc, connection_id);
        defer {
            for (closed) |*lease| lease.deinit(self.alloc);
            self.alloc.free(closed);
        }
        var cleanup_error: ?anyerror = null;
        for (closed) |lease| self.reclaimLocked(lease.blob_id) catch |err| {
            if (cleanup_error == null) cleanup_error = err;
        };
        if (cleanup_error) |err| return err;
    }

    fn reclaimLocked(self: *BlobStore, id: []const u8) !void {
        const blob = self.blobs.getPtr(id) orelse return;
        if (blob.owners.items.len != 0 or blob.borrow_count != 0 or self.leases.has(id)) return;
        if (!self.read_only) try self.deleteBacking(id);
        _ = try self.cache.remove(id);
        var removed = self.blobs.fetchRemove(id).?;
        removed.value.deinit(self.alloc);
        self.alloc.free(removed.key);
    }

    fn reclaimUnusedLocked(self: *BlobStore) !void {
        // Build an intrusive list before mutating the map: hashmap removals
        // invalidate iterators, and process-owner destructors must not allocate.
        var first: ?[]const u8 = null;
        var iterator = self.blobs.iterator();
        while (iterator.next()) |entry| {
            const blob = entry.value_ptr;
            if (blob.owners.items.len == 0 and blob.borrow_count == 0 and !self.leases.has(entry.key_ptr.*)) {
                blob.next_reclaim = first;
                first = entry.key_ptr.*;
            }
        }
        var cleanup_error: ?anyerror = null;
        while (first) |id| {
            first = self.blobs.getPtr(id).?.next_reclaim;
            self.reclaimLocked(id) catch |err| {
                if (cleanup_error == null) cleanup_error = err;
            };
        }
        if (cleanup_error) |err| return err;
    }
};

/// Zig 0.16's Darwin renamePreserve hard-links, which cannot move a directory,
/// so macOS calls the kernel's no-replace rename directly.
fn archiveDirectory(parent: std.Io.Dir, name: []const u8, archive_name: []const u8) !void {
    if (comptime @import("builtin").os.tag != .macos) return parent.renamePreserve(name, parent, archive_name, io_mod.getIo());
    const Darwin = struct {
        const rename_excl: c_uint = 0x4;
        extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
    };
    var name_buffer: [std.fs.max_name_bytes + 1]u8 = undefined;
    var archive_buffer: [std.fs.max_name_bytes + 1]u8 = undefined;
    const name_z = try std.fmt.bufPrintZ(&name_buffer, "{s}", .{name});
    const archive_z = try std.fmt.bufPrintZ(&archive_buffer, "{s}", .{archive_name});
    while (true) switch (std.posix.errno(Darwin.renameatx_np(parent.handle, name_z, parent.handle, archive_z, Darwin.rename_excl))) {
        .SUCCESS => return,
        .INTR => continue,
        .EXIST, .NOTEMPTY => return error.PathAlreadyExists,
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .NOSPC, .DQUOT => return error.NoSpaceLeft,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

/// Appends atomically to the current persisted draft; other windows' text and
/// skill edits are preserved. The caller publishes the returned draft revision.
pub fn clipboardImage(blobs: *BlobStore, draft: *drafts.Store, blob_id: []const u8) !u64 {
    var borrowed = try blobs.borrow(blob_id);
    defer borrowed.deinit();
    const ref = borrowed.ref;
    if (!std.mem.startsWith(u8, ref.mime_type, "image/")) return error.InvalidParams;
    return draft.attachImage(ref);
}

pub const CompletionKind = enum { file, command, skill, model };
pub const CompletionContext = struct {
    files: ?*const file_index.FileIndex = null,
    commands: command_specs.SlashRegistry = .{},
    skills: []const skill_runtime.Skill = &.{},
    models: output_contracts.ModelListSnapshot = .{ .ids = &.{} },
    locale: i18n.Locale = .en,
    directory_root: ?[]const u8 = null,
    loading: bool = false,
    unavailable: bool = false,
    generation: u64 = 0,
    source_revision: ?file_index.ReadableRevision = null,
};
const CompletionItem = struct {
    label: []const u8,
    insert: []const u8,
    detail: ?[]const u8 = null,
    path: ?[]const u8 = null,
    display_source: ?skill_runtime.SkillSource = null,
    /// File rows: the fuzzy match's byte ranges in `label`, ascending.
    matched_spans: ?[]const file_index.MatchSpan = null,
};

/// Session-owned file catalog. Call only under the session dispatch lock, and
/// use the same owner allocator for index preparation/poll/deinit. Scope epochs come from the
/// workspace access owner; an old scope never supplies completion candidates.
pub const FileCompletions = struct {
    index: file_index.FileIndex = .{},
    requested_epoch: ?u64 = null,
    episode_seen: bool = false,
    directory_revision: u64 = 0,

    pub fn deinit(self: *FileCompletions, alloc: Allocator) void {
        if (comptime host_target.is_wasm) {
            self.* = undefined;
            return;
        }
        self.index.deinit(alloc);
        self.* = undefined;
    }

    pub fn poll(self: *FileCompletions, alloc: Allocator) !void {
        if (comptime host_target.is_wasm) return;
        _ = try self.index.joinThreadIfDone(alloc);
    }

    pub fn updateScope(self: *FileCompletions, alloc: Allocator, scope: workspace_access.AccessScope, epoch: u64) !void {
        if (comptime host_target.is_wasm) return;
        try self.poll(alloc);
        if (self.requested_epoch == null) {
            try self.index.ensureScopeEpoch(alloc, scope, epoch);
        } else if (self.requested_epoch.? != epoch) {
            try self.index.refreshScopeEpoch(alloc, scope, epoch);
        }
        self.requested_epoch = epoch;
    }

    pub fn query(self: *FileCompletions, owner_alloc: Allocator, result_alloc: Allocator, scope: workspace_access.AccessScope, epoch: u64, text: []const u8, limit: ?usize, refresh_requested: bool) ![]u8 {
        // The JS workspace exposes commands, not a native filesystem index.
        if (comptime host_target.is_wasm) return error.CatalogUnavailable;
        const path_completion = @import("../workspace/path_completion.zig");
        const picker_path = @import("../input/file_picker_path.zig");
        var decoded: [file_index.max_path_len]u8 = undefined;
        const token = picker_path.query_at(text, text.len);
        const raw = if (token) |value| try value.decoded_query(&decoded) else text;
        if (path_completion.queryMode(raw) == .explicit_path) {
            self.directory_revision +%= 1;
            telemetry.log(.debug, "input", .{}, "directory completion started request={d}", .{self.directory_revision});
            return complete(result_alloc, .{ .directory_root = scope.primary_directory, .generation = self.directory_revision }, .file, text, limit);
        }
        try self.updateScope(owner_alloc, scope, epoch);
        if (refresh_requested) {
            const initial_load = !self.episode_seen and self.index.thread != null;
            self.episode_seen = true;
            if (!initial_load) try self.index.refreshScopeEpoch(owner_alloc, scope, epoch);
        }
        try self.poll(owner_alloc);
        const revision = self.index.readableRevision();
        const current_scope = revision.scope_epoch == epoch;
        return complete(result_alloc, .{
            .files = if (current_scope) &self.index else null,
            .loading = !current_scope or self.index.thread != null or revision.state == .loading or revision.state == .idle,
            .unavailable = revision.state == .failed,
            .source_revision = if (current_scope) revision else null,
        }, .file, text, limit);
    }
};

/// Uses the same ranking/filtering catalogs as the composer. Query is the
/// token being replaced: file paths, /commands, $skills, or model ids.
pub fn complete(alloc: Allocator, context: CompletionContext, kind: CompletionKind, query: []const u8, limit: ?usize) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidParams;
    const cap = @min(limit orelse 50, if (kind == .file) file_index.max_search_results else 1000);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(CompletionItem) = .empty;
    var unavailable = context.unavailable;
    var indexed = true;
    var source_generation = context.generation;
    var source_count: usize = 0;
    switch (kind) {
        .file => {
            const picker_path = @import("../input/file_picker_path.zig");
            const path_completion = @import("../workspace/path_completion.zig");
            var decoded: [file_index.max_path_len]u8 = undefined;
            const token = picker_path.query_at(query, query.len);
            const raw = if (token) |value| try value.decoded_query(&decoded) else query;
            const results = try a.alloc(file_index.SearchResult, cap);
            const spans = try a.alloc(file_index.MatchSpan, cap * file_index.max_path_len);
            indexed = context.directory_root == null or path_completion.queryMode(raw) != .explicit_path;
            const count = if (!indexed) directory: {
                const paths = try a.alloc(u8, cap * file_index.max_path_len);
                break :directory path_completion.complete(context.directory_root.?, raw, results, spans, paths) catch |err| switch (err) {
                    error.PathUnavailable => unavailable: {
                        unavailable = true;
                        break :unavailable 0;
                    },
                    else => return err,
                };
            } else if (context.files) |index| snapshot: {
                const revision = context.source_revision orelse index.readableRevision();
                source_generation = revision.generation;
                source_count = revision.count;
                break :snapshot try index.searchAtRevision(revision, raw, results, spans);
            } else if (context.loading or unavailable) 0 else return error.CatalogUnavailable;
            if (!indexed) source_count = count;
            for (results[0..count]) |result| {
                const path = if (result.kind == .directory and !std.mem.endsWith(u8, result.path, "/")) try std.fmt.allocPrint(a, "{s}/", .{result.path}) else result.path;
                const insert = if (std.mem.startsWith(u8, query, "@")) try picker_path.encode(a, path, .{ .quoted = if (token) |value| value.quoted else false }) else path;
                try items.append(a, .{ .label = result.path, .insert = insert, .detail = @tagName(result.kind), .matched_spans = if (result.matched_spans.len == 0) null else result.matched_spans });
            }
        },
        .command => {
            const prefix = if (std.mem.startsWith(u8, query, "/")) query else try std.fmt.allocPrint(a, "/{s}", .{query});
            const count = @min(cap, command_specs.slashCompletionCount(context.commands, prefix));
            for (0..count) |n| {
                const insert = command_specs.nthSlashCompletion(context.commands, prefix, n) orelse continue;
                try items.append(a, .{
                    .label = command_specs.nthSlashCompletionLabel(context.commands, prefix, n) orelse insert,
                    .insert = insert,
                    .detail = command_specs.nthSlashCompletionDescription(context.commands, prefix, n, context.locale),
                });
            }
        },
        .skill => {
            const marked = std.mem.startsWith(u8, query, "$");
            const raw = if (marked) query[1..] else query;
            const matches = try a.alloc(*const skill_runtime.Skill, cap);
            const count = skill_runtime.fillSkillMenuRangeAtQuery(context.skills, .all, raw, 0, matches);
            for (matches[0..count]) |skill| {
                if (skill.path.len == 0) continue;
                try items.append(a, .{
                    .label = skill.name,
                    .insert = if (marked) try std.fmt.allocPrint(a, "${s}", .{skill.name}) else skill.name,
                    .detail = skill.description,
                    .path = skill.path,
                    .display_source = skill_runtime.skillDisplaySource(context.skills, skill.*),
                });
            }
        },
        .model => {
            for (context.models.ids, 0..) |id, n| {
                if (items.items.len == cap) break;
                if (!modelMatches(context.models, id, n, query)) continue;
                try items.append(a, .{ .label = id, .insert = id, .detail = if (context.models.sources.len == context.models.ids.len) context.models.sources[n] else if (context.models.provider.isSelected()) context.models.provider.label() else null });
            }
        },
    }
    if (kind == .file) return std.json.Stringify.valueAlloc(alloc, .{ .items = items.items, .loading = context.loading, .unavailable = unavailable, .indexed = indexed, .generation = source_generation, .source_count = source_count }, .{ .emit_null_optional_fields = false });
    if (kind == .model and context.loading) return std.json.Stringify.valueAlloc(alloc, .{ .items = items.items, .loading = true }, .{ .emit_null_optional_fields = false });
    return std.json.Stringify.valueAlloc(alloc, .{ .items = items.items }, .{ .emit_null_optional_fields = false });
}

fn modelMatches(snapshot: output_contracts.ModelListSnapshot, id: []const u8, index: usize, query: []const u8) bool {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    const source = if (snapshot.sources.len == snapshot.ids.len) snapshot.sources[index] else if (snapshot.provider.isSelected()) snapshot.provider.label() else "";
    return trimmed.len == 0 or text_utils.containsIgnoreCase(id, trimmed) or text_utils.containsIgnoreCase(source, trimmed);
}

pub fn modelsList(alloc: Allocator, snapshot: output_contracts.ModelListSnapshot, query: ?[]const u8) ![]u8 {
    const filter = query orelse return snapshot.renderJson(alloc);
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    var details: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    defer details.deinit(alloc);
    var sources: std.ArrayList([]const u8) = .empty;
    defer sources.deinit(alloc);
    for (snapshot.ids, 0..) |id, n| {
        if (!modelMatches(snapshot, id, n, filter)) continue;
        try ids.append(alloc, id);
        if (snapshot.details.len == snapshot.ids.len) try details.append(alloc, snapshot.details[n]);
        if (snapshot.sources.len == snapshot.ids.len) try sources.append(alloc, snapshot.sources[n]);
    }
    var filtered = snapshot;
    filtered.ids = ids.items;
    filtered.details = details.items;
    filtered.sources = sources.items;
    return filtered.renderJson(alloc);
}

pub fn crewGet(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8, locale: i18n.Locale, options: crew_snapshot.PageOptions) ![]u8 {
    var snapshot = try crew_snapshot.durable(alloc, home_dir, workspace_root, options);
    defer snapshot.deinit(alloc);
    return snapshot.output(workspace_root, locale).renderJson(alloc);
}

pub const SuggestRequest = struct {
    context: prompt_completer.NextPromptContext,
    route: side_agent.RouteSpec,
    cancel_flag: *std.atomic.Value(bool),
    telemetry_ctx: telemetry.Context = .{},
    session_id: ?[]const u8 = null,
};

/// Execute on the host's side-job executor, not its JSON-RPC dispatch thread.
/// Reuses the planner's bounded prompt, output parser and provider side service.
/// A nonempty draft receives only its suffix, matching Ctrl+R semantics.
pub fn suggest(alloc: Allocator, request: SuggestRequest) ![]u8 {
    if (request.context.draft.len > 4 * 1024) return error.InvalidParams;
    const prompt = try prompt_completer.buildNextPromptRequest(alloc, request.context);
    defer alloc.free(prompt);
    var route = try side_agent.Route.init(alloc, request.route);
    defer route.deinit(alloc);
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = prompt }};
    const content = try side_agent.complete(alloc, &route, &messages, .{
        .instructions = prompt_completer.next_prompt_instructions,
        .cancel_flag = request.cancel_flag,
        .timeout_ms = 20_000,
        .ledger = null,
        .origin = .general,
        .telemetry_ctx = request.telemetry_ctx,
        .session_id = request.session_id,
    });
    defer if (content) |text| alloc.free(text);
    if (request.cancel_flag.load(.acquire)) return error.Cancelled;
    const prediction = if (content) |text| try prompt_completer.parseNextPrompt(alloc, text) else null;
    defer if (prediction) |text| alloc.free(text);
    const suffix: ?[]const u8 = if (prediction) |text|
        if (text.len > request.context.draft.len and std.mem.startsWith(u8, text, request.context.draft)) text[request.context.draft.len..] else null
    else
        null;
    return std.json.Stringify.valueAlloc(alloc, .{ .text = suffix }, .{ .emit_null_optional_fields = false });
}

pub const TreeAction = struct {
    action: enum { select, label, unlabel, restore, recover },
    entry_id: ?u64 = null,
    text: ?[]const u8 = null,
    backup_id: ?[]const u8 = null,
};

pub const TreeActionResult = union(enum) {
    none,
    navigation: session_tree.Navigation,
    confirmation: PreparedTreeRestore,

    pub fn deinit(self: *TreeActionResult, alloc: Allocator) void {
        switch (self.*) {
            .none => {},
            .navigation => |*navigation| navigation.deinit(alloc),
            .confirmation => |*prepared| prepared.deinit(),
        }
        self.* = undefined;
    }
};

/// Host owns worker admission and writer serialization across these calls.
/// Before mutations it must settle turns, shell jobs, child work and captures,
/// require an empty draft, and install returned Navigation into its runtime.
/// A navigation publication/hydration failure must park the writer, not resume
/// execution against stale runtime history.
pub const SessionQueries = struct {
    alloc: Allocator,
    store: session_store.Store,
    writer: *session_store.LoadedWritableSession,
    workspace_root: []const u8,
    policy: checkpoint_policy.Policy,

    pub fn tree(self: SessionQueries) ![]u8 {
        var snapshot = try self.store.treeSnapshot(self.alloc, self.writer.active_id);
        defer snapshot.deinit();
        var workspace = try workspace_coordination.Workspace.open(self.alloc, self.store.home_dir, self.workspace_root);
        defer workspace.deinit(self.alloc);
        var journals = try checkpoints.list_journals(self.alloc, workspace.workspace_root, workspace.storage_root, self.policy);
        defer journals.deinit();
        return treeJson(self.alloc, snapshot, journals.items);
    }

    pub fn fork(self: SessionQueries, entry_id: ?u64) !session_store.ForkResult {
        try self.writer.requireTreeBoundary();
        var workspace = try workspace_coordination.Workspace.open(self.alloc, self.store.home_dir, self.workspace_root);
        defer workspace.deinit(self.alloc);
        var lease = try workspace.acquire_checkpoint();
        defer lease.release();
        try workspace.require_no_pending_recovery();
        return self.store.forkSession(self.alloc, self.writer, entry_id);
    }

    pub fn treeAction(self: SessionQueries, action: TreeAction) !TreeActionResult {
        if (action.action == .restore or action.action == .recover) return .{ .confirmation = try self.prepareRestore(action) };
        const id = action.entry_id orelse return error.InvalidParams;
        try self.writer.requireTreeBoundary();
        var workspace = try workspace_coordination.Workspace.open(self.alloc, self.store.home_dir, self.workspace_root);
        defer workspace.deinit(self.alloc);
        var lease = try workspace.acquire_checkpoint();
        defer lease.release();
        try workspace.require_no_pending_recovery();
        switch (action.action) {
            .label => {
                const label = action.text orelse return error.InvalidParams;
                try self.writer.setTreeLabel(self.alloc, id, label);
                return .none;
            },
            .unlabel => {
                try self.writer.setTreeLabel(self.alloc, id, null);
                return .none;
            },
            .select => return .{ .navigation = try self.navigate(id) },
            .restore, .recover => unreachable,
        }
    }

    fn navigate(self: SessionQueries, id: u64) !session_tree.Navigation {
        return self.store.navigateTree(self.alloc, self.writer, id);
    }

    fn prepareRestore(self: SessionQueries, action: TreeAction) !PreparedTreeRestore {
        var workspace = try workspace_coordination.Workspace.open(self.alloc, self.store.home_dir, self.workspace_root);
        errdefer workspace.deinit(self.alloc);
        var lease = try workspace.acquire_checkpoint();
        errdefer lease.release();
        const recovery = action.action == .recover;
        if (!recovery) try workspace.require_no_pending_recovery();
        var journals = try checkpoints.list_journals(self.alloc, workspace.workspace_root, workspace.storage_root, self.policy);
        defer journals.deinit();
        const plan = if (recovery) recovery: {
            const backup = action.backup_id orelse return error.InvalidParams;
            // Prefer an incomplete journal for a backup that appears repeatedly.
            for ([_]bool{ true, false }) |pending_first| {
                for (journals.items) |journal| {
                    if ((journal.state == .incomplete) != pending_first or !std.mem.eql(u8, journal.backup_id, backup)) continue;
                    break :recovery try checkpoints.prepare_recovery(self.alloc, workspace.workspace_root, workspace.storage_root, journal.journal_name, self.policy);
                }
            }
            return error.WorkspaceBackupNotFound;
        } else conversation: {
            const id = action.entry_id orelse return error.InvalidParams;
            try self.writer.requireTreeBoundary();
            var snapshot = try self.store.treeSnapshot(self.alloc, self.writer.active_id);
            defer snapshot.deinit();
            if (id == 0 or id > snapshot.entries.len) return error.SessionTreeNodeNotFound;
            const entry = snapshot.entries[@intCast(id - 1)];
            const checkpoint = (if (entry.kind == .user) entry.before_checkpoint else entry.checkpoint) orelse return error.WorkspaceCheckpointUnavailable;
            break :conversation try checkpoints.prepare(self.alloc, workspace.workspace_root, workspace.storage_root, checkpoint, self.policy);
        };
        return .{ .queries = self, .workspace = workspace, .lease = lease, .plan = plan, .entry_id = action.entry_id, .recovery = recovery };
    }
};

/// A confirmation retains the exclusive workspace lease and exact preview.
/// The host must attest external writers stopped before preparing the preview,
/// and keep them stopped until deinit. The interaction requires typed RESTORE.
pub const PreparedTreeRestore = struct {
    queries: SessionQueries,
    workspace: workspace_coordination.Workspace,
    lease: workspace_coordination.Lease,
    plan: checkpoints.PreparedRestore,
    entry_id: ?u64,
    recovery: bool,
    applied: bool = false,

    pub fn deinit(self: *PreparedTreeRestore) void {
        self.plan.deinit();
        self.lease.release();
        self.workspace.deinit(self.queries.alloc);
        self.* = undefined;
    }

    /// The policy must be freshly borrowed from the current permission owners;
    /// confirmation never grants authority to a stale preview policy.
    pub fn apply(self: *PreparedTreeRestore, typed: []const u8, writers_quiescent: bool, policy: checkpoint_policy.Policy) !RestoreOutcome {
        if (self.applied) return error.InteractionClosed;
        if (!std.mem.eql(u8, typed, "RESTORE")) return error.InvalidParams;
        if (!writers_quiescent) return error.ExternalWritersAttestationRequired;
        var restored = try checkpoints.restore(self.queries.alloc, &self.plan, .{ .user_confirmed = true, .writers_quiescent = true }, policy);
        self.applied = true;
        errdefer restored.deinit(self.queries.alloc);
        switch (restored) {
            .recovery_required => return .{ .workspace = restored },
            .restored => |receipt| {
                if (self.recovery) {
                    var journals = try checkpoints.list_journals(self.queries.alloc, self.workspace.workspace_root, self.workspace.storage_root, policy);
                    defer journals.deinit();
                    for (journals.items) |journal| {
                        if (journal.state != .incomplete or !std.mem.eql(u8, journal.backup_id, self.plan.target_id)) continue;
                        try checkpoints.resolve_recovery(self.queries.alloc, self.workspace.workspace_root, self.workspace.storage_root, journal.journal_name, receipt.journal_name, policy);
                    }
                    return .{ .workspace = restored };
                }
                return .{ .workspace = restored, .navigation = try self.queries.navigate(self.entry_id.?) };
            },
        }
    }
};

pub const RestoreOutcome = struct {
    workspace: checkpoints.RestoreResult,
    navigation: ?session_tree.Navigation = null,

    pub fn deinit(self: *RestoreOutcome, alloc: Allocator) void {
        self.workspace.deinit(alloc);
        if (self.navigation) |*navigation| navigation.deinit(alloc);
        self.* = undefined;
    }
};

/// Pure encoder shared by session/tree and protocol fixtures.
pub fn treeJson(alloc: Allocator, snapshot: session_tree.Snapshot, journals: []const checkpoints.JournalInfo) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .revision = snapshot.revision,
        .selected = snapshot.selected,
        .root_checkpoint = snapshot.root_checkpoint,
        .entries = snapshot.entries,
        .backups = journals,
    }, .{});
}

fn digestHex(bytes: []const u8) [64]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "blob roundtrip verifies SHA256 before exposing bytes" {
    const alloc = std.testing.allocator;
    var store = BlobStore.init(alloc);
    defer store.deinit();
    const id = try store.put(1, "image/png", "clip.png", 6, &digestHex("abcdef"));
    try std.testing.expectError(error.BlobIncomplete, store.get(alloc, id, 0, 6));
    try std.testing.expectError(error.BlobIncomplete, store.borrow(id));
    try std.testing.expectError(error.BlobIncomplete, store.getVerified(alloc, id));
    try store.chunk(1, id, 0, "YWJj");
    try std.testing.expectError(error.BlobOffsetInvalid, store.chunk(1, id, 0, "ZGVm"));
    try store.chunk(1, id, 3, "ZGVm");
    var borrowed = try store.borrow(id);
    defer borrowed.deinit();
    const ref = borrowed.ref;
    try std.testing.expectEqualStrings("clip.png", ref.name.?);
    var verified = try store.getVerified(alloc, id);
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings("image/png", verified.mime_type);
    try std.testing.expectEqualStrings("abcdef", verified.bytes);
    verified.bytes[0] = 'X';
    var first = try store.get(alloc, id, 0, 3);
    defer first.deinit(alloc);
    try std.testing.expectEqualStrings("YWJj", first.data_b64);
    try std.testing.expect(!first.eof);
    var last = try store.get(alloc, id, 3, 200);
    defer last.deinit(alloc);
    try std.testing.expectEqualStrings("ZGVm", last.data_b64);
    try std.testing.expect(last.eof);
}

test "blob rejects SHA256 mismatch and malformed chunks" {
    const alloc = std.testing.allocator;
    var store = BlobStore.init(alloc);
    defer store.deinit();
    const id = try store.put(1, "application/octet-stream", null, 3, &digestHex("abc"));
    try std.testing.expectError(error.InvalidParams, store.chunk(1, id, 0, "!!!!"));
    try std.testing.expectError(error.BlobHashMismatch, store.chunk(1, id, 0, "YWJk"));
    try std.testing.expectError(error.BlobHashMismatch, store.get(alloc, id, 0, 3));
    try std.testing.expectError(error.BlobHashMismatch, store.borrow(id));
    try std.testing.expectError(error.InvalidParams, store.put(1, "text/plain", null, 1, "not-sha256"));
    try std.testing.expectError(error.BlobHashMismatch, store.put(1, "text/plain", null, 0, &digestHex("a")));
    const empty = try store.put(1, "text/plain", null, 0, &digestHex(""));
    var end = try store.get(alloc, empty, 0, 0);
    defer end.deinit(alloc);
    try std.testing.expect(end.eof);
    try std.testing.expectEqualStrings("", end.data_b64);
}

test "blob wire bound accounts for base64 expansion" {
    const alloc = std.testing.allocator;
    var store = BlobStore.init(alloc);
    defer store.deinit();
    const id = try store.put(1, "application/octet-stream", null, 1, &digestHex("a"));
    try std.testing.expectError(error.BlobTooLarge, store.get(alloc, id, 0, max_chunk_bytes + 1));
    const oversized = try alloc.alloc(u8, max_chunk_b64 + 4);
    defer alloc.free(oversized);
    @memset(oversized, 'A');
    try std.testing.expectError(error.BlobTooLarge, store.chunk(1, id, 0, oversized));
    try std.testing.expect(std.base64.standard.Encoder.calcSize(max_chunk_bytes) + 1024 <= wire_limit);
}

test "blob GET admits only the connection's own lease or an attached owning session" {
    const alloc = std.testing.allocator;
    var store = BlobStore.init(alloc);
    defer store.deinit();
    const upload = try store.put(1, "image/png", null, 1, &digestHex("a"));
    try store.chunk(1, upload, 0, "YQ==");
    try std.testing.expectError(error.BlobNotFound, store.getForConnection(alloc, 2, &.{}, upload, 0, 1));
    var uploaded = try store.getForConnection(alloc, 1, &.{}, upload, 0, 1);
    uploaded.deinit(alloc);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    try bytes.appendSlice(alloc, "{}");
    const download = (try store.importOwnedBytesForConnection(1, "application/json", null, &bytes, alloc)).blob_id;
    try std.testing.expectError(error.BlobNotFound, store.getForConnection(alloc, 2, &.{"session-a"}, download, 0, 2));
    var downloaded = try store.getForConnection(alloc, 1, &.{}, download, 0, 2);
    downloaded.deinit(alloc);
    const owned = (try store.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "trace", .lifetime = .until_park }, "text/plain", null, "trace")).blob_id;
    try std.testing.expectError(error.BlobNotFound, store.getForConnection(alloc, 2, &.{}, owned, 0, 5));
    try std.testing.expectError(error.BlobNotFound, store.getForConnection(alloc, 2, &.{"session-b"}, owned, 0, 5));
    var attached = try store.getForConnection(alloc, 2, &.{ "session-b", "session-a" }, owned, 0, 5);
    defer attached.deinit(alloc);
    try std.testing.expectEqualStrings("dHJhY2U=", attached.data_b64);
    try std.testing.expectError(error.BlobNotFound, store.getForConnection(alloc, 2, &.{"session-a"}, "blob-0000000000000000-99", 0, 1));
}

test "failed native blob registration removes its published payload" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    {
        var blobs = try BlobStore.open(failing.allocator(), storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        var failures: usize = 0;
        while (true) : (failures += 1) {
            failing.fail_index = failing.alloc_index + failures;
            const imported = blobs.importImage("image/png", null, "registered");
            failing.fail_index = std.math.maxInt(usize);
            if (imported) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            // Every attempt allocates a fresh id; none may leave its files.
            var iterator = blobs.directory.?.dir.iterate();
            while (try iterator.next(io_mod.getIo())) |entry| {
                if (std.mem.startsWith(u8, entry.name, "blob-")) {
                    std.debug.print("orphaned blob file after allocation failure {d}: {s}\n", .{ failures, entry.name });
                    return error.TestUnexpectedResult;
                }
            }
        }
        // The successful attempt is the only indexed and stored blob.
        try std.testing.expectEqual(@as(usize, 1), blobs.blobs.count());
        try std.testing.expect(failures > 2);
    }
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

fn retainBlobForTest(blobs: *BlobStore, owner: Owner, ref: drafts.BlobRef) !void {
    var owner_update = try blobs.prepareOwner(owner, &.{ref});
    defer owner_update.deinit();
    try owner_update.finish(null);
}

test "native lazy profile reads and empty ownership leave provider-only HOME untouched until image import" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDir(io_mod.getIo(), ".reirin", .default_dir);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "provider-only" });
    const before = try tmp.dir.statFile(io_mod.getIo(), ".reirin", .{});
    var store = try BlobStore.initProfile(alloc, home, .{ .test_nonce = 0x42 });
    defer store.deinit();
    try std.testing.expectError(error.BlobNotFound, store.get(alloc, "missing", 0, 1));
    try std.testing.expectError(error.BlobNotFound, store.get(alloc, "blob-0000000000000042-1", 0, 1));
    const owner = Owner{ .session_id = "session-a", .entity_id = "draft" };
    try std.testing.expectError(error.BlobNotFound, store.borrowForOwner(owner));
    try store.maintenanceAt(0);
    try store.closeConnection(7);
    var empty = try store.prepareOwner(owner, &.{});
    defer empty.deinit();
    try empty.finish(null);
    try std.testing.expectError(error.InvalidParams, store.put(7, "text/plain", null, 1, "not-a-digest"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io_mod.getIo(), ".reirin/daemon", .{}));
    const unchanged = try tmp.dir.statFile(io_mod.getIo(), ".reirin", .{});
    try std.testing.expectEqual(before.permissions, unchanged.permissions);
    try std.testing.expectEqual(before.mtime.nanoseconds, unchanged.mtime.nanoseconds);
    const ref = try store.importImage("image/png", "first.png", "image bytes");
    try retainBlobForTest(&store, owner, ref);
    try store.closeConnection(0);
    var backing = try tmp.dir.openDir(io_mod.getIo(), ".reirin/daemon/blobs", .{});
    defer backing.close(io_mod.getIo());
    const saved = try backing.readFileAlloc(io_mod.getIo(), "blob-0000000000000042-1.bin", alloc, .unlimited);
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("image bytes", saved);
    const settings = try tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin/settings.json", alloc, .unlimited);
    defer alloc.free(settings);
    try std.testing.expectEqualStrings("provider-only", settings);
}

test "native lazy profile serializes concurrent first imports into one durable store" {
    try @import("test_tier").requireSlow();
    const Import = struct {
        store: *BlobStore,
        start: *std.Io.Event,
        entity: []const u8,
        bytes: []const u8,
        ref: ?drafts.BlobRef = null,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.start.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch |err| {
                self.failure = err;
                return;
            };
            self.ref = self.store.importBytesForOwner(.{ .session_id = "session-a", .entity_id = self.entity }, "text/plain", null, self.bytes) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try BlobStore.initProfile(alloc, home, .{ .test_nonce = 0x42 });
    defer store.deinit();
    var start: std.Io.Event = .unset;
    var first = Import{ .store = &store, .start = &start, .entity = "first", .bytes = "first bytes" };
    var second = Import{ .store = &store, .start = &start, .entity = "second", .bytes = "second bytes" };
    const first_thread = try io_mod.spawnThread(.{}, Import.run, .{&first});
    const second_thread = io_mod.spawnThread(.{}, Import.run, .{&second}) catch |err| {
        start.set(io_mod.getIo());
        first_thread.join();
        return err;
    };
    start.set(io_mod.getIo());
    first_thread.join();
    second_thread.join();
    if (first.failure) |err| return err;
    if (second.failure) |err| return err;
    try std.testing.expect(!std.mem.eql(u8, first.ref.?.blob_id, second.ref.?.blob_id));
    var cold = try BlobStore.initProfile(alloc, home, .{});
    defer cold.deinit();
    for ([_]*Import{ &first, &second }) |imported| {
        var fetched = try cold.getVerified(alloc, imported.ref.?.blob_id);
        defer fetched.deinit(alloc);
        try std.testing.expectEqualStrings(imported.bytes, fetched.bytes);
    }
}

test "native lazy profile cold reads preserve metadata and first write preserves outstanding borrows" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const owner = Owner{ .session_id = "session-a", .entity_id = "draft" };
    {
        var store = try BlobStore.initProfile(alloc, home, .{ .test_nonce = 0x42 });
        defer store.deinit();
        _ = try store.importBytesForOwner(owner, "text/plain", "saved.txt", "persisted");
        _ = try store.importImage("image/png", null, "orphaned upload");
    }
    var backing = try tmp.dir.openDir(io_mod.getIo(), ".reirin/daemon/blobs", .{});
    defer backing.close(io_mod.getIo());
    const metadata_name = "blob-0000000000000042-1.json";
    const metadata = try backing.readFileAlloc(io_mod.getIo(), metadata_name, alloc, .unlimited);
    defer alloc.free(metadata);
    const before = try backing.statFile(io_mod.getIo(), metadata_name, .{});
    const counter = try backing.readFileAlloc(io_mod.getIo(), "next-id", alloc, .unlimited);
    defer alloc.free(counter);
    const counter_before = try backing.statFile(io_mod.getIo(), "next-id", .{});
    var cold = try BlobStore.initProfile(alloc, home, .{});
    defer cold.deinit();
    var fetched = try cold.get(alloc, "blob-0000000000000042-1", 0, 9);
    defer fetched.deinit(alloc);
    try std.testing.expectEqualStrings("cGVyc2lzdGVk", fetched.data_b64);
    var borrowed = try cold.borrowForOwner(owner);
    defer borrowed.deinit();
    try cold.maintenanceAt(0);
    try std.testing.expectError(error.BlobNotFound, cold.borrow("blob-0000000000000042-2"));
    const after = try backing.statFile(io_mod.getIo(), metadata_name, .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
    try std.testing.expectEqual(before.ctime.nanoseconds, after.ctime.nanoseconds);
    const counter_after = try backing.statFile(io_mod.getIo(), "next-id", .{});
    try std.testing.expectEqual(counter_before.inode, counter_after.inode);
    try std.testing.expectEqual(counter_before.mtime.nanoseconds, counter_after.mtime.nanoseconds);
    const metadata_after = try backing.readFileAlloc(io_mod.getIo(), metadata_name, alloc, .unlimited);
    defer alloc.free(metadata_after);
    try std.testing.expectEqualStrings(metadata, metadata_after);
    const counter_after_bytes = try backing.readFileAlloc(io_mod.getIo(), "next-id", alloc, .unlimited);
    defer alloc.free(counter_after_bytes);
    try std.testing.expectEqualStrings(counter, counter_after_bytes);
    _ = try backing.statFile(io_mod.getIo(), "blob-0000000000000042-2.bin", .{});
    _ = try cold.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "another" }, "text/plain", null, "new data");
    var bytes: [9]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 9), try borrowed.readRange(0, &bytes));
    try std.testing.expectEqualStrings("persisted", &bytes);
    try std.testing.expectEqualStrings("blob-0000000000000042-1", borrowed.ref.blob_id);
    try std.testing.expectError(error.FileNotFound, backing.statFile(io_mod.getIo(), "blob-0000000000000042-2.bin", .{}));
}

test "native lazy profile first write preserves unsafe durable path errors" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin", .data = "not a directory" });
    var store = try BlobStore.initProfile(alloc, home, .{});
    defer store.deinit();
    try std.testing.expectError(error.DurablePathUnsafe, store.importImage("image/png", null, "not persisted"));
    const unchanged = try tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin", alloc, .unlimited);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("not a directory", unchanged);
}

test "shared session and entity owners retain live borrows until last drop" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    var blobs = try BlobStore.open(alloc, storage, .{ .cache_limit_bytes = 8, .test_nonce = 0x42 });
    defer blobs.deinit();
    const ref = try blobs.importImage("image/png", null, "shared");
    const id = try alloc.dupe(u8, ref.blob_id);
    defer alloc.free(id);
    for ([_]Owner{
        .{ .session_id = "session-a", .entity_id = "draft" },
        .{ .session_id = "session-a", .entity_id = "another-entity" },
        .{ .session_id = "session-b", .entity_id = "draft" },
    }) |owner| try retainBlobForTest(&blobs, owner, ref);
    {
        var file = try io_mod.openExistingRegularFile(blobs.directory.?.dir, "blob-0000000000000042-1.json", .read_only);
        defer file.close(io_mod.getIo());
        const encoded = try io_mod.readFileToEnd(alloc, &file, 32 * 1024);
        defer alloc.free(encoded);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("owners").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 3), parsed.value.object.get("entities").?.array.items.len);
    }
    var live = try blobs.borrowBytes(id);
    var live_active = true;
    defer if (live_active) live.deinit();
    try blobs.releaseSession("session-a");
    var other = try blobs.getVerified(alloc, id);
    defer other.deinit(alloc);
    try std.testing.expectEqualStrings("shared", other.bytes);
    try blobs.releaseSession("session-b");
    try std.testing.expectEqualStrings("shared", live.bytes.?);
    const stat = try blobs.directory.?.dir.statFile(io_mod.getIo(), "blob-0000000000000042-1.bin", .{});
    try std.testing.expectEqual(@as(u64, 6), stat.size);
    try std.testing.expectEqual(@as(usize, 6), blobs.cache.residentBytes());
    live.deinit();
    live_active = false;
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(id));
    try std.testing.expectError(error.BlobNotFound, blobs.get(alloc, id, 0, 1));
    try std.testing.expectError(error.BlobNotFound, blobs.getVerified(alloc, id));
    try std.testing.expectError(error.FileNotFound, io_mod.openExistingRegularFile(blobs.directory.?.dir, "blob-0000000000000042-1.json", .read_only));
    try std.testing.expectError(error.FileNotFound, io_mod.openExistingRegularFile(blobs.directory.?.dir, "blob-0000000000000042-1.bin", .read_only));
    try std.testing.expectEqual(@as(usize, 0), blobs.cache.residentBytes());
}

test "owner replacement abort preserves upload lease and uncertain commit retains union" {
    const alloc = std.testing.allocator;
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    const owner = Owner{ .session_id = "session-a", .entity_id = "draft" };
    const old = try blobs.importImage("image/png", null, "old");
    const old_id = try alloc.dupe(u8, old.blob_id);
    defer alloc.free(old_id);
    try retainBlobForTest(&blobs, owner, old);
    const next = try blobs.importImage("image/png", null, "next");
    const next_id = try alloc.dupe(u8, next.blob_id);
    defer alloc.free(next_id);
    {
        var owner_update = try blobs.prepareOwner(owner, &.{next});
        defer owner_update.deinit();
        var readable = try blobs.getVerified(alloc, old_id);
        defer readable.deinit(alloc);
        try std.testing.expectEqualStrings("old", readable.bytes);
        try owner_update.abort();
    }
    {
        var readable = try blobs.getVerified(alloc, next_id);
        defer readable.deinit(alloc);
        try std.testing.expectEqualStrings("next", readable.bytes);
    }
    try blobs.closeConnection(0);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(next_id));
    const uncertain = try blobs.importImage("image/png", null, "uncertain");
    const uncertain_id = try alloc.dupe(u8, uncertain.blob_id);
    defer alloc.free(uncertain_id);
    {
        var owner_update = try blobs.prepareOwner(owner, &.{uncertain});
        defer owner_update.deinit();
        owner_update.preserve();
    }
    try blobs.closeConnection(0);
    for ([_][]const u8{ old_id, uncertain_id }) |id| {
        var readable = try blobs.getVerified(alloc, id);
        defer readable.deinit(alloc);
    }
    try std.testing.expectError(error.InvalidParams, blobs.borrowForOwner(owner));
    try blobs.releaseOwner(owner);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(old_id));
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(uncertain_id));
}

test "process release allocates nothing and restart reaps queued owners but preserves durable draft bytes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    {
        var blobs = try BlobStore.open(failing.allocator(), storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const shared = try blobs.importImage("image/png", null, "durable draft");
        const process = Owner{ .session_id = "session-a", .entity_id = "admitted:1", .lifetime = .process };
        try retainBlobForTest(&blobs, .{ .session_id = "session-b", .entity_id = "draft" }, shared);
        try retainBlobForTest(&blobs, process, shared);
        const queued = try blobs.importImage("image/png", null, "queued before crash");
        try retainBlobForTest(&blobs, .{ .session_id = "session-a", .entity_id = "admitted:2", .lifetime = .process }, queued);
        const last = try blobs.importImage("image/png", null, "last process ref");
        const last_owner = Owner{ .session_id = "session-a", .entity_id = "admitted:3", .lifetime = .process };
        try retainBlobForTest(&blobs, last_owner, last);
        try blobs.parkSession("session-a");
        var parked = try blobs.getVerified(alloc, queued.blob_id);
        defer parked.deinit(alloc);
        try std.testing.expectEqualStrings("queued before crash", parked.bytes);
        const allocations = failing.alloc_index;
        failing.fail_index = allocations;
        try blobs.releaseOwner(process);
        try blobs.releaseOwner(last_owner);
        try std.testing.expectEqual(allocations, failing.alloc_index);
        try std.testing.expectError(error.BlobNotFound, blobs.getVerified(alloc, "blob-0000000000000042-3"));
        // Store destruction simulates a crash: the queued Snapshot never drops
        // its process entity, and the shared file still has a stale process tag.
    }
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    var reopened = try BlobStore.open(alloc, storage, .{});
    defer reopened.deinit();
    try std.testing.expectEqual(@as(usize, 0), reopened.cache.residentBytes());
    try std.testing.expectError(error.BlobNotFound, reopened.borrow("blob-0000000000000042-2"));
    try std.testing.expectError(error.BlobNotFound, reopened.borrow("blob-0000000000000042-3"));
    var durable = try reopened.getVerified(alloc, "blob-0000000000000042-1");
    defer durable.deinit(alloc);
    try std.testing.expectEqualStrings("durable draft", durable.bytes);
    var file = try io_mod.openExistingRegularFile(reopened.directory.?.dir, "blob-0000000000000042-1.json", .read_only);
    defer file.close(io_mod.getIo());
    const encoded = try io_mod.readFileToEnd(alloc, &file, 32 * 1024);
    defer alloc.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    const entities = parsed.value.object.get("entities").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entities.len);
    try std.testing.expectEqualStrings("durable", entities[0].object.get("lifetime").?.string);
    try std.testing.expectEqualStrings("session-b", parsed.value.object.get("owners").?.array.items[0].string);
}

test "metadata-only open repairs only indexed missing sessions and keeps shared durable data" {
    const Existence = struct {
        calls: usize = 0,
        fn exists(ctx: ?*anyopaque, session_id: []const u8) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (std.mem.eql(u8, session_id, "deleted-session")) return false;
            if (std.mem.eql(u8, session_id, "session-a")) return true;
            return error.UnexpectedSessionId;
        }
    };
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const shared = try blobs.importImage("image/png", null, "shared");
        try retainBlobForTest(&blobs, .{ .session_id = "session-a", .entity_id = "draft" }, shared);
        try retainBlobForTest(&blobs, .{ .session_id = "deleted-session", .entity_id = "draft" }, shared);
        const missing = try blobs.importImage("image/png", null, "missing");
        try retainBlobForTest(&blobs, .{ .session_id = "deleted-session", .entity_id = "another" }, missing);
    }
    var existence = Existence{};
    var reopened = try BlobStore.open(alloc, storage, .{ .session_exists_ctx = &existence, .session_exists = Existence.exists });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(usize, 2), existence.calls);
    try std.testing.expectEqual(@as(usize, 0), reopened.cache.residentBytes());
    try std.testing.expectError(error.BlobNotFound, reopened.borrow("blob-0000000000000042-2"));
    var shared = try reopened.getVerified(alloc, "blob-0000000000000042-1");
    defer shared.deinit(alloc);
    try std.testing.expectEqualStrings("shared", shared.bytes);
    try reopened.parkSession("session-a");
    var fetched = try reopened.get(alloc, "blob-0000000000000042-1", 0, 6);
    defer fetched.deinit(alloc);
    try std.testing.expectEqualStrings("c2hhcmVk", fetched.data_b64);
    try std.testing.expectEqual(@as(usize, 6), reopened.cache.residentBytes());
}

test "native LRU streams oversized payloads and retained range readers deduplicate entity replay" {
    const Reader = struct {
        fn read(ctx: ?*anyopaque, offset: u64, output: []u8) anyerror!usize {
            const borrowed: *BlobBorrow = @ptrCast(@alignCast(ctx.?));
            return borrowed.readRange(offset, output);
        }
    };
    const Unknown = struct {
        bytes: []const u8,
        offset: usize = 0,
        fn read(ctx: ?*anyopaque, offset: u64, output: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (offset != self.offset) return error.BlobOffsetInvalid;
            const count = @min(@min(output.len, 3), self.bytes.len - self.offset);
            @memcpy(output[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }
    };
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    var blobs = try BlobStore.open(alloc, storage, .{ .cache_limit_bytes = 8, .test_nonce = 0x42 });
    defer blobs.deinit();
    const a = try blobs.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "detail:a", .lifetime = .until_park }, "text/plain", null, "aaaa");
    const b = try blobs.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "detail:b", .lifetime = .until_park }, "text/plain", null, "bbbb");
    for ([_][]const u8{ a.blob_id, b.blob_id }) |id| {
        var chunk = try blobs.get(alloc, id, 0, 4);
        defer chunk.deinit(alloc);
    }
    var pinned = try blobs.borrow(a.blob_id);
    var pinned_active = true;
    defer if (pinned_active) pinned.deinit();
    const large = try blobs.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "detail:large", .lifetime = .until_park }, "text/plain", null, "0123456789ab");
    var streamed = try blobs.get(alloc, large.blob_id, 2, 8);
    defer streamed.deinit(alloc);
    try std.testing.expectEqualStrings("MjM0NTY3ODk=", streamed.data_b64);
    try std.testing.expect(!streamed.eof);
    try std.testing.expectEqual(@as(usize, 8), blobs.cache.residentBytes());
    const d = try blobs.importBytesForOwner(.{ .session_id = "session-a", .entity_id = "detail:d", .lifetime = .until_park }, "text/plain", null, "dddd");
    var pressure = try blobs.get(alloc, d.blob_id, 0, 4);
    defer pressure.deinit(alloc);
    try std.testing.expectEqualStrings("aaaa", pinned.bytes.?);
    try std.testing.expect(blobs.cache.pin(b.blob_id) == null);
    pinned.deinit();
    pinned_active = false;
    var source = try blobs.borrow(large.blob_id);
    defer source.deinit();
    var tail: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try source.readRange(10, &tail));
    try std.testing.expectEqualStrings("ab", tail[0..2]);
    const owner = Owner{ .session_id = "session-a", .entity_id = "detail:reader", .lifetime = .until_park };
    const imported = try blobs.importReaderForOwner(owner, "text/plain", null, large.size, &source, Reader.read);
    const old_id = try alloc.dupe(u8, imported.blob_id);
    defer alloc.free(old_id);
    const replayed = try blobs.importBytesForOwner(owner, "text/plain", null, "0123456789ab");
    try std.testing.expectEqualStrings(old_id, replayed.blob_id);
    {
        var exact = try blobs.borrowForOwner(owner);
        defer exact.deinit();
        try std.testing.expectEqualStrings(old_id, exact.ref.blob_id);
        var prefix: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 4), try exact.readRange(0, &prefix));
        try std.testing.expectEqualStrings("0123", &prefix);
    }
    try std.testing.expectError(error.BlobNotFound, blobs.borrowForOwner(.{ .session_id = "session-a", .entity_id = "detail:missing", .lifetime = .until_park }));
    var unknown = Unknown{ .bytes = "replacement" };
    const replaced = try blobs.importReaderForOwner(owner, "text/plain", null, null, &unknown, Unknown.read);
    try std.testing.expectEqual(@as(u64, 11), replaced.size);
    try std.testing.expectEqual(@as(usize, 11), unknown.offset);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(old_id));
    var actual = try blobs.getVerified(alloc, replaced.blob_id);
    defer actual.deinit(alloc);
    try std.testing.expectEqualStrings("replacement", actual.bytes);
    try std.testing.expect(blobs.cache.residentBytes() <= 8);
}

test "download EOF releases only its viewer while upload preview keeps the fixed PUT lease" {
    // Chunking the cap-sized pending upload materializes its full 256 MiB reservation.
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "snapshot.json" });
    defer alloc.free(path);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "snapshot.json", .data = "snapshot", .flags = .{ .permissions = io_mod.private_file_permissions } });
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    const cap = @import("blob_leases.zig").max_unattached_bytes_per_connection;
    const pending = try blobs.put(1, "image/png", null, cap, &digestHex("a"));
    const pending_id = try alloc.dupe(u8, pending);
    defer alloc.free(pending_id);
    try std.testing.expectError(error.BlobTooLarge, blobs.put(1, "image/png", null, 1, &digestHex("a")));
    _ = try blobs.put(2, "image/png", null, cap, &digestHex("a"));
    const snapshot = try blobs.importFileForConnection(1, "application/json", null, path);
    const snapshot_id = try alloc.dupe(u8, snapshot.blob_id);
    defer alloc.free(snapshot_id);
    try blobs.grantConnectionLease(snapshot_id, 2);
    const deadline = blobs.leases.getDownload(2, snapshot_id).?.expires_at_ms;
    try blobs.grantConnectionLease(snapshot_id, 2);
    try std.testing.expectEqual(deadline, blobs.leases.getDownload(2, snapshot_id).?.expires_at_ms);
    var first = try blobs.getForConnection(alloc, 1, &.{}, snapshot_id, 0, 3);
    defer first.deinit(alloc);
    try std.testing.expect(!first.eof);
    var last = try blobs.getForConnection(alloc, 1, &.{}, snapshot_id, 3, 5);
    defer last.deinit(alloc);
    try std.testing.expect(last.eof);
    try std.testing.expect(blobs.leases.getDownload(1, snapshot_id) == null);
    try std.testing.expect(blobs.leases.getDownload(2, snapshot_id) != null);
    var other = try blobs.getForConnection(alloc, 2, &.{}, snapshot_id, 0, 8);
    defer other.deinit(alloc);
    try std.testing.expectEqualStrings("c25hcHNob3Q=", other.data_b64);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(snapshot_id));
    const unpublished = try blobs.importFileForConnection(1, "application/json", null, path);
    const unpublished_id = try alloc.dupe(u8, unpublished.blob_id);
    defer alloc.free(unpublished_id);
    try blobs.releaseDownloadForConnection(1, unpublished_id);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(unpublished_id));
    try std.testing.expectError(error.BlobTooLarge, blobs.put(1, "image/png", null, 1, &digestHex("a")));
    const image = try blobs.put(3, "image/png", null, 1, &digestHex("a"));
    const image_id = try alloc.dupe(u8, image);
    defer alloc.free(image_id);
    try blobs.chunk(3, image_id, 0, "YQ==");
    var preview = try blobs.getForConnection(alloc, 3, &.{}, image_id, 0, 1);
    defer preview.deinit(alloc);
    try std.testing.expect(preview.eof);
    try std.testing.expect(blobs.leases.getForConnection(3, image_id) != null);
    try blobs.closeConnection(3);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(image_id));
    const expiry: i64 = @intCast(blobs.leases.getForConnection(1, pending_id).?.expires_at_ms);
    try blobs.chunk(1, pending_id, 0, "YQ==");
    try std.testing.expectEqual(@as(i128, expiry), blobs.leases.getForConnection(1, pending_id).?.expires_at_ms);
    try blobs.maintenanceAt(expiry);
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(pending_id));
    _ = try blobs.put(1, "image/png", null, cap, &digestHex("a"));
    try blobs.closeConnection(1);
    try blobs.closeConnection(2);
    const expiring = try blobs.importFileForConnection(4, "application/json", null, path);
    const expiring_id = try alloc.dupe(u8, expiring.blob_id);
    defer alloc.free(expiring_id);
    try blobs.maintenanceAt(@intCast(blobs.leases.getDownload(4, expiring_id).?.expires_at_ms));
    try std.testing.expectError(error.BlobNotFound, blobs.borrow(expiring_id));
}

test "schema cutover preserves unsupported directories without aliasing old blob ids" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for (0..3) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
        defer alloc.free(storage);
        if (case != 0) {
            try tmp.dir.createDir(io_mod.getIo(), "blobs", io_mod.private_dir_permissions);
            const old = try tmp.dir.openDir(io_mod.getIo(), "blobs", .{});
            defer old.close(io_mod.getIo());
            try old.writeFile(io_mod.getIo(), .{ .sub_path = "blob-1.bin", .data = "preserved\x00bytes", .flags = .{ .permissions = io_mod.private_file_permissions } });
            try old.writeFile(io_mod.getIo(), .{ .sub_path = "blob-1.json", .data = "legacy metadata", .flags = .{ .permissions = io_mod.private_file_permissions } });
            if (case == 2) try old.writeFile(io_mod.getIo(), .{ .sub_path = "schema", .data = "{\"version\":1,\"nonce\":1}", .flags = .{ .permissions = io_mod.private_file_permissions } });
        }
        {
            var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
            defer blobs.deinit();
            try std.testing.expectError(error.BlobNotFound, blobs.borrow("blob-1"));
            const fresh = try blobs.importImage("image/png", null, "new");
            try std.testing.expectEqualStrings("blob-0000000000000042-1", fresh.blob_id);
            try retainBlobForTest(&blobs, .{ .session_id = "session-a", .entity_id = "draft" }, fresh);
        }
        var reopened = try BlobStore.open(alloc, storage, .{});
        defer reopened.deinit();
        var restored = try reopened.getVerified(alloc, "blob-0000000000000042-1");
        defer restored.deinit(alloc);
        try std.testing.expectEqualStrings("new", restored.bytes);
        const next = try reopened.importImage("image/png", null, "next");
        try std.testing.expectEqualStrings("blob-0000000000000042-2", next.blob_id);
        const root_dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true });
        defer root_dir.close(io_mod.getIo());
        var iterator = root_dir.iterate();
        var archives: usize = 0;
        while (try iterator.next(io_mod.getIo())) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "blobs.unsupported-")) continue;
            archives += 1;
            const archived = try root_dir.openDir(io_mod.getIo(), entry.name, .{});
            defer archived.close(io_mod.getIo());
            var data = try io_mod.openExistingRegularFile(archived, "blob-1.bin", .read_only);
            defer data.close(io_mod.getIo());
            const preserved = try io_mod.readFileToEnd(alloc, &data, 64);
            defer alloc.free(preserved);
            try std.testing.expectEqualStrings("preserved\x00bytes", preserved);
            var metadata = try io_mod.openExistingRegularFile(archived, "blob-1.json", .read_only);
            defer metadata.close(io_mod.getIo());
            const preserved_metadata = try io_mod.readFileToEnd(alloc, &metadata, 64);
            defer alloc.free(preserved_metadata);
            try std.testing.expectEqualStrings("legacy metadata", preserved_metadata);
        }
        try std.testing.expectEqual(@as(usize, if (case == 0) 0 else 1), archives);
    }
}

test "missing sessions root repairs indexed owners instead of blocking store reopen" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    const sessions = try std.fs.path.join(alloc, &.{ root, "missing-sessions" });
    defer alloc.free(sessions);
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const ref = try blobs.importImage("image/png", null, "orphan");
        try retainBlobForTest(&blobs, .{ .session_id = "missing-session", .entity_id = "draft" }, ref);
    }
    var reopened = try BlobStore.open(alloc, storage, .{ .sessions_dir = sessions });
    defer reopened.deinit();
    try std.testing.expectError(error.BlobNotFound, reopened.borrow("blob-0000000000000042-1"));
    try std.testing.expectError(error.FileNotFound, io_mod.openExistingRegularFile(reopened.directory.?.dir, "blob-0000000000000042-1.bin", .read_only));
}

test "file completion uses ranked typed workspace catalog" {
    const alloc = std.testing.allocator;
    var index: file_index.FileIndex = .{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "src/queries.zig\x00docs/readme.md\x00");
    const json = try complete(alloc, .{ .files = &index }, .file, "@queries", 1);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const item = parsed.value.object.get("items").?.array.items[0].object;
    try std.testing.expectEqualStrings("src/queries.zig", item.get("label").?.string);
    try std.testing.expectEqualStrings("@src/queries.zig", item.get("insert").?.string);
}

test "command completion preserves catalog aliases and argument completions" {
    const alloc = std.testing.allocator;
    const specs = [_]command_specs.SlashSpec{.{ .kind = .model, .command = "/model", .aliases = &.{"/m"}, .help_entry = "/model", .completion_description = "select model" }};
    const registry: command_specs.SlashRegistry = .{ .commands = &specs };
    const json = try complete(alloc, .{ .commands = registry }, .command, "/m", 1);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const item = parsed.value.object.get("items").?.array.items[0].object;
    try std.testing.expectEqualStrings(command_specs.nthSlashCompletion(registry, "/m", 0).?, item.get("insert").?.string);
    try std.testing.expectEqualStrings("select model", item.get("detail").?.string);
    const args = try complete(alloc, .{ .commands = registry }, .command, "/permissions ", 1);
    defer alloc.free(args);
    const expected = command_specs.nthSlashCompletion(registry, "/permissions ", 0).?;
    try std.testing.expect(std.mem.find(u8, args, expected) != null);
}

test "skill completion uses existing source ranking and descriptions" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "review", .description = "review changes", .path = "/skills/review", .source = .global_reirin },
        .{ .name = "writing", .description = "write prose", .path = "/skills/writing", .source = .workspace_reirin },
    };
    const json = try complete(alloc, .{ .skills = &skills }, .skill, "$review", 2);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("$review", items[0].object.get("insert").?.string);
    try std.testing.expectEqualStrings("review changes", items[0].object.get("detail").?.string);
}

test "skill completion preserves catalog paths and duplicate source identity" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "review", .description = "global review", .path = "/global/review/SKILL.md", .source = .global_reirin },
        .{ .name = "review", .description = "workspace review", .path = "/workspace/review/SKILL.md", .source = .workspace_reirin },
        .{ .name = "review-unbound", .description = "not bindable", .path = "", .source = .global_reirin },
    };
    const json = try complete(alloc, .{ .skills = &skills }, .skill, "$review", 10);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    for (items) |item| {
        const path = item.object.get("path").?.string;
        const source = item.object.get("display_source").?.string;
        if (std.mem.eql(u8, path, skills[0].path)) {
            try std.testing.expectEqualStrings("global_reirin", source);
        } else {
            try std.testing.expectEqualStrings(skills[1].path, path);
            try std.testing.expectEqualStrings("workspace_reirin", source);
        }
        try std.testing.expectEqualStrings("$review", item.object.get("insert").?.string);
    }
    const model = try complete(alloc, .{ .models = .{ .ids = &.{"example"} } }, .model, "", 1);
    defer alloc.free(model);
    try std.testing.expect(std.mem.find(u8, model, "\"path\"") == null);
    try std.testing.expect(std.mem.find(u8, model, "\"display_source\"") == null);
}

test "model completion and models list share catalog filtering" {
    const alloc = std.testing.allocator;
    const snapshot: output_contracts.ModelListSnapshot = .{ .ids = &.{ "alpha", "Beta", "beta-large" } };
    const json = try complete(alloc, .{ .models = snapshot }, .model, "BETA", 1);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Beta", items[0].object.get("insert").?.string);
    const list = try modelsList(alloc, snapshot, "BETA");
    defer alloc.free(list);
    const listed = try std.json.parseFromSlice(std.json.Value, alloc, list, .{});
    defer listed.deinit();
    try std.testing.expectEqual(@as(i64, 2), listed.value.object.get("count").?.integer);
    try std.testing.expectEqualStrings("models", listed.value.object.get("kind").?.string);
}

test "model list filtering preserves Fast support presence and ordering" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "alpha", "beta-disabled", "beta-enabled", "beta-unknown" };
    const details = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast(ids[0]), .model_type = @constCast("language"), .supports_fast_mode = true, .fast_mode_known = true },
        .{ .id = @constCast(ids[1]), .model_type = @constCast("language"), .fast_mode_known = true },
        .{ .id = @constCast(ids[2]), .model_type = @constCast("language"), .supports_fast_mode = true, .fast_mode_known = true },
        .{ .id = @constCast(ids[3]), .model_type = @constCast("language") },
    };
    const snapshot: output_contracts.ModelListSnapshot = .{
        .ids = &ids,
        .details = &details,
        .provider = @import("../config/model_provider.zig").ProviderId.named("configured"),
    };
    const json = try modelsList(alloc, snapshot, "beta");
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("models").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings(ids[1], entries[0].object.get("id").?.string);
    try std.testing.expect(!entries[0].object.get("fast_supported").?.bool);
    try std.testing.expectEqualStrings(ids[2], entries[1].object.get("id").?.string);
    try std.testing.expect(entries[1].object.get("fast_supported").?.bool);
    try std.testing.expect(entries[2].object.get("fast_supported") == null);
}

test "clipboard image preserves and persists latest draft content" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    var draft = try drafts.Store.open(alloc, path);
    defer draft.deinit();
    _ = try draft.update(0, "keep this text", &.{}, &.{"review"}, null, null);
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    const image = try blobs.put(1, "image/png", "pasted.png", 3, &digestHex("abc"));
    try std.testing.expectError(error.BlobIncomplete, clipboardImage(&blobs, &draft, image));
    try blobs.chunk(1, image, 0, "YWJj");
    try std.testing.expectEqual(@as(u64, 2), try clipboardImage(&blobs, &draft, image));
    var reopened = try drafts.Store.open(alloc, path);
    defer reopened.deinit();
    var snapshot = try reopened.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("keep this text", snapshot.draft.text);
    try std.testing.expectEqualStrings("review", snapshot.draft.skills[0]);
    try std.testing.expectEqualStrings(image, snapshot.draft.attachments[0].blob_id);
    const text = try blobs.put(1, "text/plain", null, 0, &digestHex(""));
    try std.testing.expectError(error.InvalidParams, clipboardImage(&blobs, &draft, text));
}

test "tree JSON preserves branches labels and recovery receipts" {
    const alloc = std.testing.allocator;
    var snapshot: session_tree.Snapshot = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .revision = 7,
        .selected = 1,
        .root_checkpoint = null,
        .entries = undefined,
    };
    defer snapshot.deinit();
    snapshot.entries = try snapshot.arena.allocator().alloc(session_tree.Entry, 1);
    snapshot.entries[0] = .{
        .id = 1,
        .parent_id = 0,
        .kind = .user,
        .timestamp_ms = 123,
        .text = "request",
        .label = "branch",
        .checkpoint = "after",
        .before_checkpoint = "before",
        .selected = true,
    };
    const json = try treeJson(alloc, snapshot, &.{.{
        .journal_name = "restore-1",
        .target_id = "before",
        .backup_id = "backup",
        .state = .incomplete,
    }});
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const tree = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 7), tree.get("revision").?.integer);
    const entry = tree.get("entries").?.array.items[0].object;
    try std.testing.expectEqualStrings("branch", entry.get("label").?.string);
    try std.testing.expectEqualStrings("before", entry.get("before_checkpoint").?.string);
    const backup = tree.get("backups").?.array.items[0].object;
    try std.testing.expectEqualStrings("incomplete", backup.get("state").?.string);
    try std.testing.expectEqualStrings("backup", backup.get("backup_id").?.string);
}

test "crew query returns canonical output contract JSON" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    const json = try crewGet(alloc, path, path, .en, .{});
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const crew = parsed.value.object;
    try std.testing.expectEqualStrings("crew", crew.get("kind").?.string);
    try std.testing.expectEqualStrings(path, crew.get("workspace_root").?.string);
    try std.testing.expectEqual(@as(i64, 0), crew.get("xp").?.integer);
    try std.testing.expect(crew.contains("counters"));
    try std.testing.expect(crew.contains("recent_awards"));
}

test "native image import owns verified bytes independently of caller" {
    const alloc = std.testing.allocator;
    var store = BlobStore.init(alloc);
    defer store.deinit();
    var bytes = "image bytes".*;
    const image = try store.importImage("image/png", "image.png", &bytes);
    @memset(&bytes, 'X');
    var verified = try store.getVerified(alloc, image.blob_id);
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings("image bytes", verified.bytes);
    try std.testing.expectEqualStrings("image/png", verified.mime_type);
    try std.testing.expectEqual(@as(u64, bytes.len), image.size);
    try std.testing.expectError(error.InvalidParams, store.importImage("text/plain", null, "text"));
}

test "session file import accepts finalized paths beneath linked temp directories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "finalized.md", .data = "finalized trace", .flags = .{ .permissions = io_mod.private_file_permissions } });
    tmp.dir.symLink(io_mod.getIo(), ".", "linked", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return @import("test_tier").skip(.platform_unsupported, "filesystem does not permit symlinks");
        return err;
    };
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "linked", "finalized.md" });
    defer alloc.free(path);
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    const ref = try blobs.importFileForSession("session-a", "text/markdown", null, path);
    var actual = try blobs.getVerified(alloc, ref.blob_id);
    defer actual.deinit(alloc);
    try std.testing.expectEqualStrings("finalized trace", actual.bytes);
}

test "session file import preserves finalized bytes and persisted SHA256" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    const path = try std.fs.path.join(alloc, &.{ root, "finalized.md" });
    defer alloc.free(path);
    const finalized = "# Trace\r\n[REDACTED] /workspace/file\n\x00\xfffinal\n";
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "finalized.md", .data = finalized, .flags = .{ .permissions = io_mod.private_file_permissions } });
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const ref = try blobs.importFileForSession("session-a", "text/markdown", "finalized.md", path);
        try std.testing.expectEqualStrings("blob-0000000000000042-1", ref.blob_id);
        try std.testing.expectEqualStrings("text/markdown", ref.mime_type);
        try std.testing.expectEqualStrings("finalized.md", ref.name.?);
        try std.testing.expectEqual(@as(u64, finalized.len), ref.size);
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "finalized.md", .data = "changed after import" });
        var actual = try blobs.getVerified(alloc, ref.blob_id);
        defer actual.deinit(alloc);
        try std.testing.expectEqualSlices(u8, finalized, actual.bytes);
        var metadata = try io_mod.openExistingRegularFile(blobs.directory.?.dir, "blob-0000000000000042-1.json", .read_only);
        defer metadata.close(io_mod.getIo());
        const encoded = try io_mod.readFileToEnd(alloc, &metadata, 32 * 1024);
        defer alloc.free(encoded);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(&digestHex(finalized), parsed.value.object.get("sha256").?.string);
        try std.testing.expectEqualStrings("session-a", parsed.value.object.get("owners").?.array.items[0].string);
    }
    var reopened = try BlobStore.open(alloc, storage, .{});
    defer reopened.deinit();
    var actual = try reopened.getVerified(alloc, "blob-0000000000000042-1");
    defer actual.deinit(alloc);
    try std.testing.expectEqualSlices(u8, finalized, actual.bytes);
}

test "session file import supports blobs larger than a wire frame without truncation" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    const source = try std.fs.path.join(alloc, &.{ path, "large.md" });
    defer alloc.free(source);
    const bytes = try alloc.alloc(u8, wire_limit + 7);
    defer alloc.free(bytes);
    for (bytes, 0..) |*byte, index| byte.* = @truncate(index);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "large.md", .data = bytes, .flags = .{ .permissions = io_mod.private_file_permissions } });
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    const ref = try blobs.importFileForSession("session-a", "text/markdown", null, source);
    try std.testing.expectEqual(@as(u64, bytes.len), ref.size);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const length = @min(max_chunk_bytes, bytes.len - offset);
        var chunk = try blobs.get(alloc, ref.blob_id, offset, length);
        defer chunk.deinit(alloc);
        const decoded = try alloc.alloc(u8, length);
        defer alloc.free(decoded);
        try std.base64.standard.Decoder.decode(decoded, chunk.data_b64);
        try std.testing.expectEqualSlices(u8, bytes[offset..][0..length], decoded);
        offset += length;
        try std.testing.expectEqual(offset == bytes.len, chunk.eof);
    }
    try std.testing.expectError(error.BlobTooLarge, blobs.get(alloc, ref.blob_id, 0, max_chunk_bytes + 1));
}

test "session file import rejects unsupported sizes and file growth without publishing truncated bytes" {
    const FileSize = struct {
        var base: std.Io = undefined;
        var oversized: bool = true;

        fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            var result = try base.vtable.fileStat(userdata, file);
            result.size = if (oversized) std.math.maxInt(u64) else result.size - 1;
            return result;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "finalized.md" });
    defer alloc.free(path);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "finalized.md", .data = "complete file", .flags = .{ .permissions = io_mod.private_file_permissions } });
    var blobs = BlobStore.init(alloc);
    defer blobs.deinit();
    FileSize.base = io_mod.getIo();
    var vtable = FileSize.base.vtable.*;
    vtable.fileStat = FileSize.stat;
    io_mod.setIo(.{ .userdata = FileSize.base.userdata, .vtable = &vtable });
    defer io_mod.setIo(FileSize.base);
    FileSize.oversized = true;
    try std.testing.expectError(error.BlobTooLarge, blobs.importFileForSession("session-a", "text/markdown", null, path));
    FileSize.oversized = false;
    try std.testing.expectError(error.BlobTooLarge, blobs.importFileForSession("session-a", "text/markdown", null, path));
    try std.testing.expectError(error.BlobNotFound, blobs.borrow("blob-1"));
    io_mod.setIo(FileSize.base);
    const ref = try blobs.importFileForSession("session-a", "text/markdown", null, path);
    try std.testing.expectEqualStrings("blob-2", ref.blob_id);
}

test "session park releases trace entities without affecting durable images and other sessions" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);
    const path = try std.fs.path.join(alloc, &.{ root, "finalized.md" });
    defer alloc.free(path);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "finalized.md", .data = "final trace", .flags = .{ .permissions = io_mod.private_file_permissions } });
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const image = try blobs.importImage("image/png", "native.png", "native image");
        const uploaded = try blobs.put(1, "image/jpeg", null, 6, &digestHex("abcdef"));
        try blobs.chunk(1, uploaded, 0, "YWJjZGVm");
        var draft = try drafts.Store.open(alloc, root);
        defer draft.deinit();
        try draft.bindBlobs(&blobs, "session-a");
        _ = try clipboardImage(&blobs, &draft, image.blob_id);
        _ = try clipboardImage(&blobs, &draft, uploaded);
        _ = try blobs.importFileForSession("session-b", "text/markdown", null, path);
        var owner = "session-a".*;
        _ = try blobs.importFileForSession(&owner, "text/markdown", null, path);
        @memset(&owner, 'X');
        _ = try blobs.importFileForSession("session-a", "text/markdown", null, path);
    }
    {
        var blobs = try BlobStore.open(alloc, storage, .{});
        defer blobs.deinit();
        try blobs.parkSession("session-a");
        try blobs.parkSession("session-a");
        try blobs.releaseSession("unknown-session");
        for ([_][]const u8{ "blob-0000000000000042-4", "blob-0000000000000042-5" }) |id| {
            try std.testing.expectError(error.BlobNotFound, blobs.borrow(id));
            try std.testing.expectError(error.BlobNotFound, blobs.get(alloc, id, 0, 1));
            try std.testing.expectError(error.BlobNotFound, blobs.getVerified(alloc, id));
        }
        for ([_][]const u8{ "blob-0000000000000042-4.json", "blob-0000000000000042-4.bin", "blob-0000000000000042-5.json", "blob-0000000000000042-5.bin" }) |name| {
            try std.testing.expectError(error.FileNotFound, io_mod.openExistingRegularFile(blobs.directory.?.dir, name, .read_only));
        }
        var other = try blobs.getVerified(alloc, "blob-0000000000000042-3");
        defer other.deinit(alloc);
        try std.testing.expectEqualStrings("final trace", other.bytes);
    }
    var blobs = try BlobStore.open(alloc, storage, .{});
    defer blobs.deinit();
    try std.testing.expectError(error.BlobNotFound, blobs.borrow("blob-0000000000000042-4"));
    try std.testing.expectError(error.BlobNotFound, blobs.borrow("blob-0000000000000042-5"));
    try blobs.releaseSession("session-b");
    const next = try blobs.importImage("image/png", null, "next image");
    try std.testing.expectEqualStrings("blob-0000000000000042-6", next.blob_id);
    var draft = try drafts.Store.open(alloc, root);
    defer draft.deinit();
    var snapshot = try draft.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 2), snapshot.draft.attachments.len);
    var native = try blobs.getVerified(alloc, snapshot.draft.attachments[0].blob_id);
    defer native.deinit(alloc);
    try std.testing.expectEqualStrings("native image", native.bytes);
    var uploaded = try blobs.getVerified(alloc, snapshot.draft.attachments[1].blob_id);
    defer uploaded.deinit(alloc);
    try std.testing.expectEqualStrings("abcdef", uploaded.bytes);
}

test "durable blobs restore draft image bytes after reopening" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    const storage = try std.fs.path.join(alloc, &.{ path, "blobs" });
    defer alloc.free(storage);
    var id: []u8 = undefined;
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        var draft = try drafts.Store.open(alloc, path);
        defer draft.deinit();
        try draft.bindBlobs(&blobs, "image-session");
        const uploaded = try blobs.put(1, "image/png", "clip.png", 6, &digestHex("abcdef"));
        id = try alloc.dupe(u8, uploaded);
        errdefer alloc.free(id);
        try blobs.chunk(1, uploaded, 0, "YWJj");
        try blobs.chunk(1, uploaded, 3, "ZGVm");
        _ = try clipboardImage(&blobs, &draft, uploaded);
        _ = try blobs.importImage("image/jpeg", null, "native");
        _ = try blobs.put(1, "text/plain", null, 0, &digestHex(""));
    }
    defer alloc.free(id);
    var blobs = try BlobStore.open(alloc, storage, .{});
    defer blobs.deinit();
    var draft = try drafts.Store.open(alloc, path);
    defer draft.deinit();
    var snapshot = try draft.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(id, snapshot.draft.attachments[0].blob_id);
    var bytes = try blobs.getVerified(alloc, snapshot.draft.attachments[0].blob_id);
    defer bytes.deinit(alloc);
    try std.testing.expectEqualStrings("abcdef", bytes.bytes);
    try std.testing.expectEqualStrings("image/png", bytes.mime_type);
    const next = try blobs.importImage("image/png", null, "next");
    try std.testing.expectEqualStrings("blob-0000000000000042-4", next.blob_id);
}

test "durable blob reload verifies stored SHA256" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    const storage = try std.fs.path.join(alloc, &.{ path, "blobs" });
    defer alloc.free(storage);
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const ref = try blobs.importImage("image/png", null, "abcdef");
        var owner_update = try blobs.prepareOwner(.{ .session_id = "image-session", .entity_id = "draft" }, &.{ref});
        defer owner_update.deinit();
        try owner_update.finish(null);
        try io_mod.durableReplaceVerified(alloc, &blobs.directory.?, "blob-0000000000000042-1.bin", "abcdeg");
    }
    var reopened = try BlobStore.open(alloc, storage, .{});
    defer reopened.deinit();
    try std.testing.expectEqual(@as(usize, 0), reopened.cache.residentBytes());
    try std.testing.expectError(error.BlobHashMismatch, reopened.getVerified(alloc, "blob-0000000000000042-1"));
}

test "durable blob reload rejects stored size mismatches" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "abcde", "abcdefg", "" }) |corrupt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(path);
        const storage = try std.fs.path.join(alloc, &.{ path, "blobs" });
        defer alloc.free(storage);
        {
            var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
            defer blobs.deinit();
            const ref = try blobs.importImage("image/png", null, "abcdef");
            var owner_update = try blobs.prepareOwner(.{ .session_id = "image-session", .entity_id = "draft" }, &.{ref});
            defer owner_update.deinit();
            try owner_update.finish(null);
            try io_mod.durableReplaceVerified(alloc, &blobs.directory.?, "blob-0000000000000042-1.bin", corrupt);
        }
        var reopened = try BlobStore.open(alloc, storage, .{});
        defer reopened.deinit();
        try std.testing.expectError(error.BlobHashMismatch, reopened.getVerified(alloc, "blob-0000000000000042-1"));
    }
}

test "reopening never reuses an interrupted upload identity" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    const storage = try std.fs.path.join(alloc, &.{ path, "blobs" });
    defer alloc.free(storage);
    {
        var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x42 });
        defer blobs.deinit();
        const id = try blobs.put(1, "image/png", null, 3, &digestHex("abc"));
        try std.testing.expectEqualStrings("blob-0000000000000042-1", id);
    }
    var blobs = try BlobStore.open(alloc, storage, .{});
    defer blobs.deinit();
    try std.testing.expectError(error.BlobNotFound, blobs.borrow("blob-0000000000000042-1"));
    const next = try blobs.importImage("image/png", null, "abc");
    try std.testing.expectEqualStrings("blob-0000000000000042-2", next.blob_id);
}

test "model list filtering preserves actual provider sources and capability alignment" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "vendor/slash/model", "remote/peer/model" };
    const sources = [_][]const u8{ "local", "remote" };
    const details = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast(ids[0]), .model_type = @constCast("language"), .fast_mode_known = true, .supports_fast_mode = true },
        .{ .id = @constCast(ids[1]), .model_type = @constCast("language"), .fast_mode_known = true, .supports_fast_mode = false },
    };
    const snapshot: output_contracts.ModelListSnapshot = .{ .ids = &ids, .details = &details, .sources = &sources, .provider = @import("../config/model_provider.zig").ProviderId.named("local") };
    for (sources, 0..) |source, index| {
        const json = try modelsList(alloc, snapshot, source);
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        const models = parsed.value.object.get("models").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), models.len);
        try std.testing.expectEqualStrings(ids[index], models[0].object.get("id").?.string);
        try std.testing.expectEqualStrings(source, models[0].object.get("source").?.string);
        try std.testing.expectEqual(index == 0, models[0].object.get("fast_supported").?.bool);
    }
}

test "host file completion repeats a loading query after index publication" {
    const alloc = std.testing.allocator;
    var catalog: FileCompletions = .{ .requested_epoch = 0 };
    defer catalog.deinit(alloc);
    const scope = workspace_access.AccessScope.primaryOnly("/workspace");
    const loading = try catalog.query(alloc, alloc, scope, 0, "@target", 10, false);
    defer alloc.free(loading);
    var before = try std.json.parseFromSlice(std.json.Value, alloc, loading, .{});
    defer before.deinit();
    try std.testing.expect(before.value.object.get("loading").?.bool);
    try std.testing.expectEqual(@as(usize, 0), before.value.object.get("items").?.array.items.len);
    try catalog.index.buildFromRaw(alloc, "target.txt\n");
    const ready = try catalog.query(alloc, alloc, scope, 0, "@target", 10, false);
    defer alloc.free(ready);
    var after = try std.json.parseFromSlice(std.json.Value, alloc, ready, .{});
    defer after.deinit();
    try std.testing.expect(!after.value.object.get("loading").?.bool);
    try std.testing.expectEqualStrings("target.txt", after.value.object.get("items").?.array.items[0].object.get("label").?.string);
}

test "host explicit directory completion lists workspace root without an index" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "c.txt", .{});
    file.close(std.testing.io);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var catalog: FileCompletions = .{};
    defer catalog.deinit(alloc);
    const reply = try catalog.query(alloc, alloc, workspace_access.AccessScope.primaryOnly(root), 1, "@./", 10, false);
    defer alloc.free(reply);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, reply, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("indexed").?.bool);
    try std.testing.expectEqualStrings("./c.txt", parsed.value.object.get("items").?.array.items[0].object.get("label").?.string);
    try std.testing.expect(catalog.index.thread == null);
}

test "BlobStore releaseSession evicts unpinned cached bytes from RAM" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const storage = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(storage);

    var blobs = try BlobStore.open(alloc, storage, .{ .test_nonce = 0x55 });
    defer blobs.deinit();
    const ref = try blobs.importImage("image/png", null, "cached-bytes");
    const id = try alloc.dupe(u8, ref.blob_id);
    defer alloc.free(id);
    try retainBlobForTest(&blobs, .{ .session_id = "session-a", .entity_id = "draft" }, ref);
    try retainBlobForTest(&blobs, .{ .session_id = "session-b", .entity_id = "draft" }, ref);

    var chunk = try blobs.get(alloc, id, 0, 12);
    chunk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 12), blobs.cache.residentBytes());

    try blobs.releaseSession("session-a");
    try std.testing.expectEqual(@as(usize, 0), blobs.cache.residentBytes());

    // Remaining owner can still load from disk on demand.
    var verified = try blobs.getVerified(alloc, id);
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings("cached-bytes", verified.bytes);
}
