const std = @import("std");
const io_mod = @import("../shared/io.zig");
const queries = @import("queries.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

/// Half-open UTF-8 byte offsets into Draft.text, owned by the editing client.
pub const AttachmentSpan = struct {
    start: u32,
    end: u32,
};

pub const BlobRef = struct {
    blob_id: []const u8,
    mime_type: []const u8,
    size: u64,
    name: ?[]const u8 = null,
    source_path: ?[]const u8 = null,
    span: ?AttachmentSpan = null,
};

/// Client-owned presentation metadata, independent of admitted skill selection.
pub const SkillToken = struct {
    start: u32,
    end: u32,
    name: []const u8,
    path: []const u8,
    display_source: ?@import("../skills/skill_contract.zig").SkillSource = null,
    owns_trailing_separator: bool = false,
};

/// Editable execution selection; unlike SkillToken.path, this is authoritative.
pub const SkillPath = struct {
    name: []const u8,
    path: []const u8,
};

pub const Draft = struct {
    revision: u64 = 0,
    text: []const u8 = "",
    attachments: []const BlobRef = &.{},
    skills: []const []const u8 = &.{},
    skill_tokens: ?[]const SkillToken = null,
    skill_paths: ?[]const SkillPath = null,
};

pub const UpdateParams = struct {
    base_revision: u64,
    text: []const u8,
    attachments: []const BlobRef,
    skills: []const []const u8,
    skill_tokens: ?[]const SkillToken = null,
    skill_paths: ?[]const SkillPath = null,
};

/// Decodes the draft/update boundary without discarding malformed span metadata.
/// The caller owns the parsed allocation and must deinit it.
pub fn parseUpdate(alloc: Allocator, params: std.json.Value) !std.json.Parsed(UpdateParams) {
    if (params != .object) return error.InvalidParams;
    if (params.object.get("attachments")) |attachments| {
        if (attachments != .array) return error.InvalidParams;
        for (attachments.array.items) |attachment| {
            if (attachment != .object) return error.InvalidParams;
            const span = attachment.object.get("span") orelse continue;
            if (span == .null) continue;
            if (span != .object) return error.InvalidParams;
            inline for (.{ "start", "end" }) |key| {
                const value = span.object.get(key) orelse return error.InvalidParams;
                if (value != .integer or std.math.cast(u32, value.integer) == null) return error.InvalidParams;
            }
        }
    }
    if (params.object.get("skill_tokens")) |tokens| {
        if (tokens != .null) {
            if (tokens != .array) return error.InvalidParams;
            for (tokens.array.items) |token| {
                if (token != .object) return error.InvalidParams;
                inline for (.{ "start", "end" }) |key| {
                    const value = token.object.get(key) orelse return error.InvalidParams;
                    if (value != .integer or std.math.cast(u32, value.integer) == null) return error.InvalidParams;
                }
            }
        }
    }
    if (params.object.get("skill_paths")) |paths| {
        if (paths != .null) {
            if (paths != .array or paths.array.items.len > @import("../session/session_codec.zig").max_recovery_skill_bindings) return error.InvalidParams;
            for (paths.array.items) |binding| {
                if (binding != .object) return error.InvalidParams;
                inline for (.{ "name", "path" }) |key| {
                    const value = binding.object.get(key) orelse return error.InvalidParams;
                    if (value != .string) return error.InvalidParams;
                }
            }
        }
    }
    return std.json.parseFromValue(UpdateParams, alloc, params, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidParams,
    };
}

/// A supplied span is authoritative: text edits cannot move or infer it.
pub fn validateAttachmentSpans(text: []const u8, attachments: []const BlobRef) error{InvalidParams}!void {
    const image_attachments = @import("../images/image_attachments.zig");
    var has_span = false;
    for (attachments, 0..) |attachment, index| {
        const span = attachment.span orelse continue;
        if (!has_span) {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
            has_span = true;
        }
        if (span.start >= span.end or span.end > text.len or
            !isUtf8Boundary(text, span.start) or !isUtf8Boundary(text, span.end)) return error.InvalidParams;
        const token = image_attachments.matchImagePlaceholder(text, span.start) orelse return error.InvalidParams;
        if (token.id == 0 or token.length != span.end - span.start) return error.InvalidParams;
        for (attachments[0..index]) |prior| {
            const other = prior.span orelse continue;
            if (span.start < other.end and other.start < span.end) return error.InvalidParams;
        }
    }
}

fn validateSkillTokens(text: []const u8, attachments: []const BlobRef, skills: []const []const u8, tokens: ?[]const SkillToken) error{InvalidParams}!void {
    const supplied = tokens orelse return;
    if (supplied.len > 0 and !std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
    for (supplied, 0..) |token, index| {
        if (token.start >= token.end or token.end > text.len or
            !isUtf8Boundary(text, token.start) or !isUtf8Boundary(text, token.end)) return error.InvalidParams;
        const literal = text[token.start..token.end];
        if (token.name.len == 0 or literal[0] != '$' or !std.mem.eql(u8, literal[1..], token.name)) return error.InvalidParams;
        const selected = for (skills) |name| {
            if (std.mem.eql(u8, name, token.name)) break true;
        } else false;
        if (!selected) return error.InvalidParams;
        for (supplied[0..index]) |prior| {
            if (token.start < prior.end and prior.start < token.end) return error.InvalidParams;
        }
        for (attachments) |attachment| {
            const span = attachment.span orelse continue;
            if (token.start < span.end and span.start < token.end) return error.InvalidParams;
        }
    }
}

fn validateSkillPaths(skills: []const []const u8, paths: ?[]const SkillPath) error{InvalidParams}!void {
    const supplied = paths orelse return;
    if (supplied.len > @import("../session/session_codec.zig").max_recovery_skill_bindings) return error.InvalidParams;
    for (supplied) |binding| {
        if (!std.fs.path.isAbsolute(binding.path) or binding.path.len > std.Io.Dir.max_path_bytes or
            std.mem.findScalar(u8, binding.path, 0) != null) return error.InvalidParams;
        const selected = for (skills) |name| {
            if (std.ascii.eqlIgnoreCase(name, binding.name)) break true;
        } else false;
        if (!selected) return error.InvalidParams;
    }
}

fn isUtf8Boundary(text: []const u8, offset: usize) bool {
    return offset == text.len or (text[offset] & 0xc0) != 0x80;
}

/// Declared spans identify entities even when equal placeholder literals repeat.
/// Only attachments without spans participate in the legacy ordinal fallback.
pub fn matchImageAttachment(draft: Draft, offset: usize) ?struct { index: usize, length: usize } {
    const token = @import("../images/image_attachments.zig").matchImagePlaceholder(draft.text, offset) orelse return null;
    for (draft.attachments, 0..) |attachment, index| {
        const span = attachment.span orelse continue;
        if (span.start == offset and span.end - span.start == token.length) return .{ .index = index, .length = token.length };
    }
    if (token.id == 0 or token.id > draft.attachments.len or draft.attachments[token.id - 1].span != null) return null;
    return .{ .index = token.id - 1, .length = token.length };
}

/// Owns all backing memory for draft, independently of the Store and its inputs.
/// The caller must deinit the snapshot when finished with it.
pub const Snapshot = struct {
    draft: Draft,
    arena: std.heap.ArenaAllocator,
    /// Admission-only provenance; not part of Draft or draft.json. The original
    /// draft stays unchanged so cancellation restores exactly what was typed.
    skill_selection: ?@import("skill_selection.zig").Selection = null,
    /// Accepted originals, unlike observer copies, keep their upload bytes until
    /// the actual root/queue owner is destroyed or cancellation restores them.
    blob_retention: ?struct { blobs: *queries.BlobStore, owner: queries.Owner } = null,

    /// Copies editable input only; accepted execution provenance is not a draft.
    pub fn dupeOriginal(self: Snapshot, alloc: Allocator) !Snapshot {
        return copySnapshot(alloc, self.draft, null);
    }

    pub fn deinit(self: *Snapshot) void {
        if (self.blob_retention) |retention| retention.blobs.releaseOwner(retention.owner) catch |err| {
            telemetry.log(.err, "host", .{}, "admitted blob release failed err={s}", .{@errorName(err)});
        };
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const RestoreResult = struct {
    snapshot: Snapshot,
    /// A published merge still owns the new revision and retires its queue.
    persistence_error: ?error{DurableReplacePostRenameFailed} = null,
};

/// Holds the draft lock and both snapshots while the host prepares all model,
/// replay, and transport effects. Publishing is the final fallible operation.
pub const PreparedRestoreQueued = struct {
    store: ?*Store = null,
    next: ?Snapshot = null,
    result: ?Snapshot = null,
    published: bool = false,
    committed: bool = false,

    pub fn restoredSnapshot(self: *const PreparedRestoreQueued) ?*const Snapshot {
        return if (self.result) |*value| value else null;
    }

    pub fn publish(self: *PreparedRestoreQueued) !?error{DurableReplacePostRenameFailed} {
        std.debug.assert(!self.published);
        const persistence_error = if (self.next) |next| try self.store.?.commitPreparedReplacementLocked(next) else null;
        self.next = null;
        self.published = true;
        return persistence_error;
    }

    pub fn commit(self: *PreparedRestoreQueued) ?Snapshot {
        std.debug.assert(self.published and !self.committed);
        const result = self.result;
        self.result = null;
        if (self.store) |store| store.mutex.unlock(io_mod.getIo());
        self.store = null;
        self.committed = true;
        return result;
    }

    pub fn deinit(self: *PreparedRestoreQueued) void {
        std.debug.assert(!self.published or self.committed);
        if (self.next) |*value| value.deinit();
        if (self.result) |*value| value.deinit();
        if (self.store) |store| store.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }
};

// Defaults are useful for a new Draft, but not for decoding durable state:
// a missing required field must not silently turn corruption into an empty draft.
const PersistedDraft = struct {
    revision: u64,
    text: []const u8,
    attachments: []const BlobRef,
    skills: []const []const u8,
    skill_tokens: ?[]const SkillToken = null,
    skill_paths: ?[]const SkillPath = null,
};

const draft_file = "draft.json";

/// Borrows the exact current draft while holding its revision lock. Preparation
/// and discard never change draft content, revision, or the durable target.
pub const PreparedConsume = struct {
    store: ?*Store,
    draft: Draft,
    next_revision: u64,
    staged: ?io_mod.StagedDurableReplace = null,
    staged_ready: bool = false,
    published: bool = false,
    blob_update: ?queries.OwnerUpdate = null,

    pub fn deinit(self: *PreparedConsume) void {
        // Once persistence publishes, the caller must commit admission rather
        // than turn a post-rename durability error into an apparent rollback.
        std.debug.assert(!self.published or self.store == null);
        if (self.blob_update) |*update| update.deinit();
        if (self.staged) |*staged| staged.deinit();
        if (self.store) |store| store.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }

    /// An admission-owned copy can carry frozen skill provenance independently
    /// of the shared draft. The caller owns the returned snapshot.
    pub fn copy(self: *const PreparedConsume, alloc: Allocator) !Snapshot {
        var snapshot = try copySnapshot(alloc, self.draft, null);
        errdefer snapshot.deinit();
        const store = self.store.?;
        if (store.blobs) |blobs| {
            const entity_id = try std.fmt.allocPrint(snapshot.arena.allocator(), "admitted:{d}", .{self.draft.revision});
            const owner: queries.Owner = .{
                .session_id = try snapshot.arena.allocator().dupe(u8, store.blob_session_id.?),
                .entity_id = entity_id,
                .lifetime = .process,
            };
            var update = try blobs.prepareOwner(owner, self.draft.attachments);
            defer update.deinit();
            errdefer update.abort() catch |err| logBlobOwnerFailure(err);
            try update.finish(null);
            snapshot.blob_retention = .{ .blobs = blobs, .owner = owner };
        }
        return snapshot;
    }

    pub fn stage(self: *PreparedConsume) !void {
        return self.stageWithOps(self.store.?.durable_ops);
    }

    fn stageWithOps(self: *PreparedConsume, ops: io_mod.DurableOps) !void {
        std.debug.assert(!self.staged_ready and !self.published);
        const store = self.store.?;
        if (self.blob_update == null) self.blob_update = try store.prepareBlobUpdate(&.{});
        if (store.dir) |*dir| {
            var out: std.Io.Writer.Allocating = .init(store.alloc);
            defer out.deinit();
            // An Allocating writer fails only when it cannot grow.
            std.json.Stringify.value(Draft{ .revision = self.next_revision }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
            self.staged = try io_mod.stageDurableReplaceVerifiedWithOps(store.alloc, dir, draft_file, out.written(), ops);
        }
        self.staged_ready = true;
    }
};

/// Possession requires the infallible memory and admission commits, including
/// when rename succeeded but final durability confirmation failed.
pub const ConsumeCommit = struct {
    prepared: *PreparedConsume,
    persistence_error: ?error{DurableReplacePostRenameFailed} = null,
};

/// A single session's revision-checked shared draft. The host owns one Store per
/// session; all operations except open/deinit are serialized by the mutex.
pub const Store = struct {
    alloc: Allocator,
    dir: ?io_mod.VerifiedDir = null,
    current: Snapshot,
    mutex: std.Io.Mutex = .init,
    indeterminate: bool = false,
    durable_ops: io_mod.DurableOps = .{},
    blobs: ?*queries.BlobStore = null,
    blob_session_id: ?[]u8 = null,
    /// The newest revision a submission consumed. A second submit of that
    /// revision lost a race to an identical send, not to newer input.
    consumed_revision: ?u64 = null,

    /// Restricted hosts retain the same revision and restore rules without disk I/O.
    pub fn initMemory(alloc: Allocator) Store {
        return .{ .alloc = alloc, .current = .{ .draft = .{}, .arena = std.heap.ArenaAllocator.init(alloc) } };
    }

    /// Opens an existing absolute session directory without following symlinks.
    /// Only an absent draft.json starts an empty revision-zero draft.
    pub fn open(alloc: Allocator, session_dir: []const u8) !Store {
        var dir = io_mod.VerifiedDir{
            .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }),
        };
        errdefer dir.close();
        return .{
            .alloc = alloc,
            .dir = dir,
            .current = try loadSnapshot(alloc, &dir),
        };
    }

    /// Activates backing for the current revision without editing or consuming
    /// the draft. A post-rename result requires the session owner to adopt its
    /// writer, even though the draft must be reopened before another mutation.
    pub fn persistTo(self: *Store, session_dir: []const u8) !?error{DurableReplacePostRenameFailed} {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        std.debug.assert(self.dir == null);
        try self.requireKnownState();
        var dir = io_mod.VerifiedDir{
            .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }),
        };
        errdefer dir.close();
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        std.json.Stringify.value(self.current.draft, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
        var staged = try io_mod.stageDurableReplaceVerifiedWithOps(self.alloc, &dir, draft_file, out.written(), self.durable_ops);
        defer staged.deinit();
        const published = try staged.publish();
        self.dir = dir;
        self.indeterminate = published.persistence_error != null;
        return published.persistence_error;
    }

    /// A parked session keeps its revision and blob binding in memory but must
    /// not hold its directory for the daemon's lifetime; reopen reattaches.
    pub fn releaseDirectory(self: *Store) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.dir) |*dir| dir.close();
        self.dir = null;
    }

    /// Restores the backing released at park before any draft operation.
    pub fn reattachDirectory(self: *Store, session_dir: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        std.debug.assert(self.dir == null);
        self.dir = .{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    }

    /// The owner must stop concurrent operations before deinitializing the Store.
    pub fn deinit(self: *Store) void {
        self.current.deinit();
        if (self.dir) |*dir| dir.close();
        if (self.blob_session_id) |id| self.alloc.free(id);
        self.* = undefined;
    }

    /// Binds the exact durable draft read on attach, without acquiring a writer
    /// or reading any bytes into a second cache. Saved teardown keeps this owner.
    pub fn bindBlobs(self: *Store, blobs: *queries.BlobStore, session_id: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        std.debug.assert(self.blobs == null);
        const owned_id = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_id);
        var owner_update = try self.prepareDraftOwner(blobs, owned_id, self.current.draft.attachments);
        defer owner_update.deinit();
        try owner_update.finish(null);
        self.blobs = blobs;
        self.blob_session_id = owned_id;
    }

    /// Returns a deep copy owned by the caller, including attachment metadata.
    pub fn snapshot(self: *Store, alloc: Allocator) !Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        return copySnapshot(alloc, self.current.draft, null);
    }

    /// True when `revision` was itself sent by a submission, so a client still
    /// holding it must not restore or resend it.
    pub fn wasConsumed(self: *Store, revision: u64) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.consumed_revision == revision;
    }

    pub fn isEmpty(self: *Store) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        const draft = self.current.draft;
        return draft.text.len == 0 and draft.attachments.len == 0 and draft.skills.len == 0;
    }

    /// Copies the inputs; a stale revision changes neither memory nor disk.
    /// After DraftConflict, snapshot provides the current draft for error data.
    pub fn update(
        self: *Store,
        base_revision: u64,
        text: []const u8,
        attachments: []const BlobRef,
        skills: []const []const u8,
        skill_tokens: ?[]const SkillToken,
        skill_paths: ?[]const SkillPath,
    ) !u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        if (base_revision != self.current.draft.revision) return error.DraftConflict;
        try validateAttachmentSpans(text, attachments);
        try validateSkillTokens(text, attachments, skills, skill_tokens);
        try validateSkillPaths(skills, skill_paths);

        const revision = try std.math.add(u64, base_revision, 1);
        var next = try copySnapshot(self.alloc, .{
            .revision = revision,
            .text = text,
            .attachments = attachments,
            .skills = skills,
            .skill_tokens = skill_tokens,
            .skill_paths = skill_paths,
        }, null);
        errdefer next.deinit();
        try self.replaceLocked(next);
        return revision;
    }

    /// Appends a pasted image to the latest draft, without a read/update race.
    pub fn attachImage(self: *Store, blob: BlobRef) !u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();

        var draft = self.current.draft;
        draft.revision = try std.math.add(u64, draft.revision, 1);
        var next = try copySnapshot(self.alloc, draft, blob);
        errdefer next.deinit();
        try validateAttachmentSpans(next.draft.text, next.draft.attachments);
        try validateSkillTokens(next.draft.text, next.draft.attachments, next.draft.skills, next.draft.skill_tokens);
        try self.replaceLocked(next);
        return draft.revision;
    }

    /// Validates revision and lends its content without copying or mutation.
    /// Deinit the token on abort; after persistence publishes, commit is required.
    pub fn prepareConsume(self: *Store, revision: u64) !PreparedConsume {
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        if (revision != self.current.draft.revision) return error.DraftConflict;
        return .{
            .store = self,
            .draft = self.current.draft,
            .next_revision = try std.math.add(u64, revision, 1),
        };
    }

    /// All admission allocation and authority preparation must precede this
    /// publish. A pre-rename error leaves the original draft intact. A returned
    /// authority requires commit even when its persistence_error is non-null.
    pub fn persistPreparedConsume(self: *Store, prepared: *PreparedConsume) !ConsumeCommit {
        std.debug.assert(prepared.store == self and prepared.staged_ready and !prepared.published);
        const published = if (prepared.staged) |*staged| try staged.publish() else io_mod.PublishedDurableReplace{};
        prepared.published = true;
        finishBlobUpdate(&prepared.blob_update, published.persistence_error != null);
        return .{ .prepared = prepared, .persistence_error = published.persistence_error };
    }

    /// Transfers the former draft to the caller without allocation or I/O.
    /// The caller must immediately commit the already-prepared admission.
    pub fn commitConsume(self: *Store, authority: ConsumeCommit) Snapshot {
        const prepared = authority.prepared;
        std.debug.assert(prepared.store == self and prepared.published);
        const consumed = self.current;
        self.current = .{
            .draft = .{ .revision = prepared.next_revision },
            .arena = std.heap.ArenaAllocator.init(self.alloc),
        };
        if (authority.persistence_error != null) self.indeterminate = true;
        self.consumed_revision = prepared.draft.revision;
        prepared.store = null;
        self.mutex.unlock(io_mod.getIo());
        return consumed;
    }

    /// Restores a cancelled prompt only while its consumed draft remains untouched.
    /// A newer revision, including a newer empty draft, always wins over restoration.
    /// Returns the restored caller-owned snapshot, or null without writing anything.
    pub fn restore(self: *Store, alloc: Allocator, consumed: Draft) !?Snapshot {
        var prepared = try self.prepareRestoreActive(alloc, consumed);
        defer prepared.deinit();
        const persistence_error = try prepared.publish();
        var restored = prepared.commit();
        if (persistence_error) |err| {
            if (restored) |*value| value.deinit();
            return err;
        }
        return restored;
    }

    pub fn prepareRestoreActive(self: *Store, alloc: Allocator, consumed: Draft) !PreparedRestoreQueued {
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        const consumed_revision = std.math.add(u64, consumed.revision, 1) catch {
            self.mutex.unlock(io_mod.getIo());
            return .{};
        };
        const current = self.current.draft;
        if (current.revision != consumed_revision or current.text.len != 0 or
            current.attachments.len != 0 or current.skills.len != 0)
        {
            self.mutex.unlock(io_mod.getIo());
            return .{};
        }
        try validateAttachmentSpans(consumed.text, consumed.attachments);
        try validateSkillTokens(consumed.text, consumed.attachments, consumed.skills, consumed.skill_tokens);
        try validateSkillPaths(consumed.skills, consumed.skill_paths);
        var draft = consumed;
        draft.revision = try std.math.add(u64, current.revision, 1);
        var next = try copySnapshot(self.alloc, draft, null);
        errdefer next.deinit();
        const restored = try copySnapshot(alloc, draft, null);
        return .{ .store = self, .next = next, .result = restored };
    }

    /// Queued prompts were accepted but not delivered. Restore them in FIFO
    /// order before the latest shared text, preserving every newer attachment
    /// and selected name under this one draft lock and one new revision.
    pub fn restoreQueued(self: *Store, alloc: Allocator, queued: []const Draft) !?RestoreResult {
        var prepared = try self.prepareRestoreQueued(alloc, queued);
        defer prepared.deinit();
        const persistence_error = try prepared.publish();
        const restored = prepared.commit() orelse return null;
        return .{ .snapshot = restored, .persistence_error = persistence_error };
    }

    pub fn prepareRestoreQueued(self: *Store, alloc: Allocator, queued: []const Draft) !PreparedRestoreQueued {
        if (queued.len == 0) return .{};
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        try self.requireKnownState();
        var next: Snapshot = .{ .draft = .{}, .arena = std.heap.ArenaAllocator.init(self.alloc) };
        errdefer next.deinit();
        const a = next.arena.allocator();
        const current = self.current.draft;
        var text: std.ArrayList(u8) = .empty;
        var attachments: std.ArrayList(BlobRef) = .empty;
        var skills: std.ArrayList([]const u8) = .empty;
        var skill_tokens: std.ArrayList(SkillToken) = .empty;
        var has_skill_tokens = current.skill_tokens != null;
        var skill_paths: std.ArrayList(SkillPath) = .empty;
        var has_skill_paths = current.skill_paths != null;
        for (current.attachments) |attachment| try attachments.append(a, try copyBlob(a, attachment));
        for (queued, 0..) |draft, index| {
            try validateAttachmentSpans(draft.text, draft.attachments);
            try validateSkillTokens(draft.text, draft.attachments, draft.skills, draft.skill_tokens);
            try validateSkillPaths(draft.skills, draft.skill_paths);
            if (index > 0) try text.appendSlice(a, "\n\n");
            const attachment_start = attachments.items.len;
            const first_image_id = try std.math.add(usize, attachment_start, 1);
            for (draft.attachments) |attachment| try attachments.append(a, try copyBlob(a, attachment));
            const tokens = try copySkillTokens(a, draft.skill_tokens orelse &.{});
            try appendRestoredText(a, &text, draft, first_image_id, attachments.items[attachment_start..], tokens);
            try skill_tokens.appendSlice(a, tokens);
            has_skill_tokens = has_skill_tokens or draft.skill_tokens != null;
            for (draft.skills) |name| try appendRestoredSkill(a, &skills, name);
            for (draft.skill_paths orelse &.{}) |binding| try appendRestoredSkillPath(a, &skill_paths, binding);
            has_skill_paths = has_skill_paths or draft.skill_paths != null;
        }
        if (current.text.len > 0) try text.appendSlice(a, "\n\n");
        for (attachments.items[0..current.attachments.len]) |*attachment| {
            if (attachment.span) |span| attachment.span = .{
                .start = std.math.cast(u32, try std.math.add(usize, text.items.len, span.start)) orelse return error.InvalidParams,
                .end = std.math.cast(u32, try std.math.add(usize, text.items.len, span.end)) orelse return error.InvalidParams,
            };
        }
        const current_tokens = try copySkillTokens(a, current.skill_tokens orelse &.{});
        try rebaseCopiedSkillTokens(current.skill_tokens orelse &.{}, current_tokens, 0, current.text.len, text.items.len);
        try skill_tokens.appendSlice(a, current_tokens);
        try text.appendSlice(a, current.text);
        for (current.skills) |name| try appendRestoredSkill(a, &skills, name);
        for (current.skill_paths orelse &.{}) |binding| try appendRestoredSkillPath(a, &skill_paths, binding);
        next.draft = .{
            .revision = try std.math.add(u64, current.revision, 1),
            .text = text.items,
            .attachments = attachments.items,
            .skills = skills.items,
            .skill_tokens = if (has_skill_tokens) skill_tokens.items else null,
            .skill_paths = if (has_skill_paths) skill_paths.items else null,
        };
        const restored = try copySnapshot(alloc, next.draft, null);
        return .{ .store = self, .next = next, .result = restored };
    }

    fn requireKnownState(self: *const Store) !void {
        if (self.indeterminate) return error.DurableReplacePostRenameFailed;
    }

    /// Caller holds mutex and has prepared every returned snapshot and queue
    /// retirement. Takes next on either returned outcome; an error is strictly
    /// pre-publish and leaves next with the caller and current unchanged.
    fn commitPreparedReplacementLocked(self: *Store, next: Snapshot) !?error{DurableReplacePostRenameFailed} {
        var blob_update = try self.prepareBlobUpdate(next.draft.attachments);
        defer if (blob_update) |*owner_update| owner_update.deinit();
        errdefer if (blob_update) |*owner_update| owner_update.abort() catch |err| logBlobOwnerFailure(err);
        var persistence_error: ?error{DurableReplacePostRenameFailed} = null;
        if (self.dir) |*dir| {
            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            std.json.Stringify.value(next.draft, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
            var staged = try io_mod.stageDurableReplaceVerifiedWithOps(self.alloc, dir, draft_file, out.written(), self.durable_ops);
            defer staged.deinit();
            persistence_error = (try staged.publish()).persistence_error;
        }
        finishBlobUpdate(&blob_update, persistence_error != null);
        self.current.deinit();
        self.current = next;
        if (persistence_error != null) self.indeterminate = true;
        return persistence_error;
    }

    // Takes ownership of next only on success. Ordinary updates and cancellation
    // restoration retain the same durable replacement and uncertainty policy.
    fn replaceLocked(self: *Store, next: Snapshot) !void {
        var blob_update = try self.prepareBlobUpdate(next.draft.attachments);
        defer if (blob_update) |*owner_update| owner_update.deinit();
        var published = false;
        errdefer if (!published) {
            if (blob_update) |*owner_update| owner_update.abort() catch |err| logBlobOwnerFailure(err);
        };
        if (self.dir) |*dir| {
            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            std.json.Stringify.value(next.draft, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
            io_mod.durableReplaceVerified(self.alloc, dir, draft_file, out.written()) catch |err| {
                // Rename may already have committed. Do not let an old in-memory
                // revision overwrite that file; reopen to establish its authority.
                if (err == error.DurableReplacePostRenameFailed) {
                    self.indeterminate = true;
                    published = true;
                    finishBlobUpdate(&blob_update, true);
                }
                return err;
            };
        }
        published = true;
        finishBlobUpdate(&blob_update, false);
        self.current.deinit();
        self.current = next;
    }

    fn prepareBlobUpdate(self: *Store, refs: []const BlobRef) !?queries.OwnerUpdate {
        const blobs = self.blobs orelse return null;
        return try self.prepareDraftOwner(blobs, self.blob_session_id.?, refs);
    }

    fn prepareDraftOwner(self: *Store, blobs: *queries.BlobStore, session_id: []const u8, refs: []const BlobRef) !queries.OwnerUpdate {
        const owner: queries.Owner = .{ .session_id = session_id, .entity_id = "draft" };
        // The store validates every desired ref before adding ownership. Keep
        // the ordinary path metadata-only; byte borrows below are needed only
        // when carrying authentic unavailable placeholders through an edit.
        if (blobs.prepareOwner(owner, refs)) |prepared| {
            return prepared;
        } else |err| if (err != error.BlobNotFound) return err;
        var available: std.ArrayList(BlobRef) = .empty;
        defer available.deinit(self.alloc);
        var filtered = false;
        for (refs, 0..) |ref, index| {
            var borrowed = blobs.borrow(ref.blob_id) catch |err| switch (err) {
                error.BlobNotFound => {
                    // Only unchanged metadata already present in the saved
                    // draft is an unavailable placeholder. New guessed IDs and
                    // rewritten descriptions still fail strict admission.
                    const existing = for (self.current.draft.attachments) |prior| {
                        if (sameBlobRef(prior, ref)) break true;
                    } else false;
                    if (!existing) return err;
                    if (!filtered) {
                        try available.appendSlice(self.alloc, refs[0..index]);
                        filtered = true;
                    }
                    continue;
                },
                else => return err,
            };
            defer borrowed.deinit();
            if (filtered) try available.append(self.alloc, ref);
        }
        return blobs.prepareOwner(owner, if (filtered) available.items else refs);
    }
};

fn sameBlobRef(lhs: BlobRef, rhs: BlobRef) bool {
    return lhs.size == rhs.size and std.mem.eql(u8, lhs.blob_id, rhs.blob_id) and
        std.mem.eql(u8, lhs.mime_type, rhs.mime_type) and
        (if (lhs.name) |name| rhs.name != null and std.mem.eql(u8, name, rhs.name.?) else rhs.name == null);
}

fn logBlobOwnerFailure(err: anyerror) void {
    telemetry.log(.err, "host", .{}, "blob owner finalization retained references err={s}", .{@errorName(err)});
}

/// Owner deletion is cleanup after the product commit, not permission to reject
/// an accepted draft. An unresolved token keeps its durable union on failure.
fn finishBlobUpdate(update: *?queries.OwnerUpdate, uncertain: bool) void {
    if (update.*) |*value| {
        if (uncertain) value.preserve() else value.finish(null) catch |err| {
            value.preserve();
            logBlobOwnerFailure(err);
        };
    }
}

fn loadSnapshot(alloc: Allocator, dir: *io_mod.VerifiedDir) !Snapshot {
    var result = Snapshot{ .draft = .{}, .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer result.deinit();
    var file = io_mod.openExistingRegularFile(dir.dir, draft_file, .read_only) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &file, std.math.maxInt(usize));
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSliceLeaky(PersistedDraft, result.arena.allocator(), bytes, .{
        .allocate = .alloc_always,
    });
    try validateAttachmentSpans(parsed.text, parsed.attachments);
    try validateSkillTokens(parsed.text, parsed.attachments, parsed.skills, parsed.skill_tokens);
    try validateSkillPaths(parsed.skills, parsed.skill_paths);
    result.draft = .{
        .revision = parsed.revision,
        .text = parsed.text,
        .attachments = parsed.attachments,
        .skills = parsed.skills,
        .skill_tokens = parsed.skill_tokens,
        .skill_paths = parsed.skill_paths,
    };
    return result;
}

// Optional append avoids a temporary attachment array on the clipboard path.
fn copySnapshot(alloc: Allocator, draft: Draft, appended: ?BlobRef) !Snapshot {
    var result = Snapshot{ .draft = draft, .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer result.deinit();
    const a = result.arena.allocator();
    const attachment_count = try std.math.add(usize, draft.attachments.len, @intFromBool(appended != null));
    const attachments = try a.alloc(BlobRef, attachment_count);
    for (draft.attachments, attachments[0..draft.attachments.len]) |blob, *copy| {
        copy.* = try copyBlob(a, blob);
    }
    if (appended) |blob| attachments[draft.attachments.len] = try copyBlob(a, blob);
    const skills = try a.alloc([]const u8, draft.skills.len);
    for (draft.skills, skills) |skill, *copy| copy.* = try a.dupe(u8, skill);
    const skill_tokens = if (draft.skill_tokens) |tokens| try copySkillTokens(a, tokens) else null;
    const skill_paths = if (draft.skill_paths) |paths| try copySkillPaths(a, paths) else null;
    result.draft = .{
        .revision = draft.revision,
        .text = try a.dupe(u8, draft.text),
        .attachments = attachments,
        .skills = skills,
        .skill_tokens = skill_tokens,
        .skill_paths = skill_paths,
    };
    return result;
}

fn copyBlob(alloc: Allocator, blob: BlobRef) !BlobRef {
    return .{
        .blob_id = try alloc.dupe(u8, blob.blob_id),
        .mime_type = try alloc.dupe(u8, blob.mime_type),
        .size = blob.size,
        .name = if (blob.name) |name| try alloc.dupe(u8, name) else null,
        .source_path = if (blob.source_path) |path| try alloc.dupe(u8, path) else null,
        .span = blob.span,
    };
}

fn copySkillTokens(alloc: Allocator, tokens: []const SkillToken) ![]SkillToken {
    const copies = try alloc.alloc(SkillToken, tokens.len);
    for (tokens, copies) |token, *copy| {
        copy.* = token;
        copy.name = try alloc.dupe(u8, token.name);
        copy.path = try alloc.dupe(u8, token.path);
    }
    return copies;
}

fn appendRestoredSkill(alloc: Allocator, skills: *std.ArrayList([]const u8), name: []const u8) !void {
    for (skills.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    try skills.append(alloc, try alloc.dupe(u8, name));
}

fn copySkillPaths(alloc: Allocator, paths: []const SkillPath) ![]SkillPath {
    const copies = try alloc.alloc(SkillPath, paths.len);
    for (paths, copies) |binding, *copy| copy.* = .{
        .name = try alloc.dupe(u8, binding.name),
        .path = try alloc.dupe(u8, binding.path),
    };
    return copies;
}

fn appendRestoredSkillPath(alloc: Allocator, paths: *std.ArrayList(SkillPath), binding: SkillPath) !void {
    for (paths.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.name, binding.name) and std.mem.eql(u8, existing.path, binding.path)) return;
    }
    if (paths.items.len == @import("../session/session_codec.zig").max_recovery_skill_bindings) return error.InvalidParams;
    try paths.append(alloc, .{ .name = try alloc.dupe(u8, binding.name), .path = try alloc.dupe(u8, binding.path) });
}

/// Current images retain their IDs; queued images receive fresh IDs. Rebase
/// declared spans during this known rewrite without claiming matching literals.
fn appendRestoredText(alloc: Allocator, text: *std.ArrayList(u8), draft: Draft, first_image_id: usize, attachments: []BlobRef, skill_tokens: []SkillToken) !void {
    const image_attachments = @import("../images/image_attachments.zig");
    _ = try std.math.add(usize, first_image_id, draft.attachments.len);
    const seen = try alloc.alloc(bool, draft.attachments.len);
    @memset(seen, false);
    const start = text.items.len;
    var cursor: usize = 0;
    var copied_through: usize = 0;
    while (cursor < draft.text.len) {
        const match = matchImageAttachment(draft, cursor) orelse {
            cursor += 1;
            continue;
        };
        try rebaseCopiedSkillTokens(draft.skill_tokens orelse &.{}, skill_tokens, copied_through, cursor, text.items.len);
        try text.appendSlice(alloc, draft.text[copied_through..cursor]);
        var buffer: [64]u8 = undefined;
        const token_start = text.items.len;
        try text.appendSlice(alloc, try image_attachments.formatImagePlaceholder(&buffer, first_image_id + match.index));
        if (draft.attachments[match.index].span != null) attachments[match.index].span = .{
            .start = std.math.cast(u32, token_start) orelse return error.InvalidParams,
            .end = std.math.cast(u32, text.items.len) orelse return error.InvalidParams,
        };
        seen[match.index] = true;
        cursor += match.length;
        copied_through = cursor;
    }
    try rebaseCopiedSkillTokens(draft.skill_tokens orelse &.{}, skill_tokens, copied_through, draft.text.len, text.items.len);
    try text.appendSlice(alloc, draft.text[copied_through..]);
    for (seen, 0..) |present, index| {
        if (present) continue;
        if (text.items.len > start) try text.append(alloc, ' ');
        var buffer: [64]u8 = undefined;
        try text.appendSlice(alloc, try image_attachments.formatImagePlaceholder(&buffer, first_image_id + index));
    }
}

fn rebaseCopiedSkillTokens(originals: []const SkillToken, copies: []SkillToken, raw_start: usize, raw_end: usize, target_start: usize) !void {
    for (originals, copies) |original, *copy| {
        if (original.start < raw_start or original.end > raw_end) continue;
        copy.start = std.math.cast(u32, try std.math.add(usize, target_start, original.start - raw_start)) orelse return error.InvalidParams;
        copy.end = std.math.cast(u32, try std.math.add(usize, target_start, original.end - raw_start)) orelse return error.InvalidParams;
    }
}

test "queued draft restoration prefixes original skill image and ban state without replacing newer entities" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, "[Image #1] $keep pasted", &.{.{ .blob_id = "newer-image", .mime_type = "image/png", .size = 4, .name = "newer.png" }}, &.{"keep"}, null, null);
    const outcome = (try store.restoreQueued(alloc, &.{
        .{ .revision = 0, .text = "[Image #1] $review", .attachments = &.{.{ .blob_id = "queued-image", .mime_type = "image/png", .size = 8, .name = "queued.png" }}, .skills = &.{"review"} },
        .{ .revision = 1, .text = "skip !$banned now", .skills = &.{"banned"} },
    })).?;
    var restored = outcome.snapshot;
    try std.testing.expect(outcome.persistence_error == null);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u64, 2), restored.draft.revision);
    try std.testing.expectEqualStrings("[Image #2] $review\n\nskip !$banned now\n\n[Image #1] $keep pasted", restored.draft.text);
    try std.testing.expectEqual(@as(usize, 2), restored.draft.attachments.len);
    try std.testing.expectEqualStrings("newer-image", restored.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("newer.png", restored.draft.attachments[0].name.?);
    try std.testing.expectEqualStrings("queued-image", restored.draft.attachments[1].blob_id);
    try std.testing.expectEqualStrings("review", restored.draft.skills[0]);
    try std.testing.expectEqualStrings("banned", restored.draft.skills[1]);
    try std.testing.expectEqualStrings("keep", restored.draft.skills[2]);
    var retained = try store.snapshot(alloc);
    defer retained.deinit();
    try std.testing.expectEqualStrings(restored.draft.text, retained.draft.text);
}

test "queued draft restoration allocation failure keeps accepted inputs and newer shared draft" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var store = Store.initMemory(alloc);
            defer store.deinit();
            _ = try store.update(0, "new", &.{}, &.{"keep"}, null, null);
            var restored = store.restoreQueued(alloc, &.{.{ .text = "queued $review", .skills = &.{"review"} }}) catch |err| {
                try std.testing.expectEqual(@as(u64, 1), store.current.draft.revision);
                try std.testing.expectEqualStrings("new", store.current.draft.text);
                try std.testing.expectEqualStrings("keep", store.current.draft.skills[0]);
                return err;
            };
            defer restored.?.snapshot.deinit();
            try std.testing.expect(restored.?.persistence_error == null);
            try std.testing.expectEqual(@as(u64, 2), restored.?.snapshot.draft.revision);
            try std.testing.expectEqualStrings("queued $review\n\nnew", restored.?.snapshot.draft.text);
        }
    }.run, .{});
}

test "prepared queued restoration aborts without mutation and commits without allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing.allocator();
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, "new", &.{}, &.{"keep"}, null, null);
    const queued = [_]Draft{.{ .text = "queued $release", .skills = &.{"release"} }};
    {
        var abandoned = try store.prepareRestoreQueued(alloc, &queued);
        defer abandoned.deinit();
        try std.testing.expectEqualStrings("queued $release\n\nnew", abandoned.restoredSnapshot().?.draft.text);
    }
    var unchanged = try store.snapshot(alloc);
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(u64, 1), unchanged.draft.revision);
    try std.testing.expectEqualStrings("new", unchanged.draft.text);
    var prepared = try store.prepareRestoreQueued(alloc, &queued);
    defer prepared.deinit();
    try std.testing.expect((try prepared.publish()) == null);
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    var committed = prepared.commit().?;
    defer committed.deinit();
    try std.testing.expectEqual(allocations, failing.alloc_index);
    try std.testing.expectEqual(@as(u64, 2), committed.draft.revision);
    try std.testing.expectEqualStrings("queued $release\n\nnew", committed.draft.text);
    try std.testing.expectEqualStrings("release", committed.draft.skills[0]);
    try std.testing.expectEqualStrings("keep", committed.draft.skills[1]);
    try std.testing.expectEqualStrings("new", unchanged.draft.text);
}

test "queued restore retires the published merge once despite directory sync uncertainty" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const Fault = struct {
        before_publish: bool,
        fn syncFile(raw: ?*anyopaque, _: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.before_publish) return error.TestBeforePublish;
        }
        fn syncDir(raw: ?*anyopaque, _: std.Io.Dir) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!self.before_publish) return error.TestAfterPublish;
        }
    };
    for ([_]bool{ true, false }) |before_publish| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(session_dir);
        {
            var store = try Store.open(alloc, session_dir);
            defer store.deinit();
            _ = try store.update(0, "new", &.{}, &.{"keep"}, null, null);
            var fault: Fault = .{ .before_publish = before_publish };
            store.durable_ops = .{ .ctx = &fault, .sync_file = Fault.syncFile, .sync_dir = Fault.syncDir };
            const queued = [_]Draft{.{ .text = "queued $release", .skills = &.{"release"} }};
            if (before_publish) {
                // The injected temp sync fails before rename; the durable layer
                // reports every pre-rename cause as one public error.
                try std.testing.expectError(error.DurableReplacePreRenameFailed, store.restoreQueued(alloc, &queued));
                try std.testing.expect(!store.indeterminate);
                try std.testing.expectEqual(@as(u64, 1), store.current.draft.revision);
                try std.testing.expectEqualStrings("new", store.current.draft.text);
            } else {
                var result = (try store.restoreQueued(alloc, &queued)).?;
                defer result.snapshot.deinit();
                try std.testing.expectEqual(error.DurableReplacePostRenameFailed, result.persistence_error.?);
                try std.testing.expect(store.indeterminate);
                try std.testing.expectEqual(@as(u64, 2), result.snapshot.draft.revision);
                try std.testing.expectEqualStrings("queued $release\n\nnew", result.snapshot.draft.text);
                try std.testing.expectEqualStrings(result.snapshot.draft.text, store.current.draft.text);
                try std.testing.expectError(error.DurableReplacePostRenameFailed, store.restoreQueued(alloc, &queued));
            }
        }
        var reopened = try Store.open(alloc, session_dir);
        defer reopened.deinit();
        var current = try reopened.snapshot(alloc);
        defer current.deinit();
        try std.testing.expectEqual(@as(u64, if (before_publish) 1 else 2), current.draft.revision);
        try std.testing.expectEqualStrings(if (before_publish) "new" else "queued $release\n\nnew", current.draft.text);
        try std.testing.expectEqualStrings(if (before_publish) "keep" else "release", current.draft.skills[0]);
    }
}

test "draft conflict preserves the current caller-owned snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();

    var initial = try store.snapshot(alloc);
    defer initial.deinit();
    try std.testing.expectEqual(@as(u64, 0), initial.draft.revision);
    try std.testing.expectEqualStrings("", initial.draft.text);

    var text = "draft".*;
    var blob_id = "blob-1".*;
    var mime_type = "image/png".*;
    var name = "paste.png".*;
    var skill = "review".*;
    var attachments = [_]BlobRef{.{
        .blob_id = &blob_id,
        .mime_type = &mime_type,
        .size = 42,
        .name = &name,
    }};
    var skills = [_][]const u8{&skill};
    try std.testing.expectEqual(@as(u64, 1), try store.update(0, &text, &attachments, &skills, null, null));
    @memset(&text, 'x');
    @memset(&blob_id, 'x');
    @memset(&mime_type, 'x');
    @memset(&name, 'x');
    @memset(&skill, 'x');
    attachments[0].size = 99;
    skills[0] = "changed";

    try std.testing.expectError(error.DraftConflict, store.update(0, "stale", &.{}, &.{}, null, null));
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 1), current.draft.revision);
    try std.testing.expectEqualStrings("draft", current.draft.text);
    try std.testing.expectEqual(@as(usize, 1), current.draft.attachments.len);
    try std.testing.expectEqualStrings("blob-1", current.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("image/png", current.draft.attachments[0].mime_type);
    try std.testing.expectEqual(@as(u64, 42), current.draft.attachments[0].size);
    try std.testing.expectEqualStrings("paste.png", current.draft.attachments[0].name.?);
    try std.testing.expectEqual(@as(usize, 1), current.draft.skills.len);
    try std.testing.expectEqualStrings("review", current.draft.skills[0]);

    _ = try store.update(1, "replacement", &.{}, &.{}, null, null);
    try std.testing.expectEqualStrings("draft", current.draft.text);
    try std.testing.expectEqualStrings("blob-1", current.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("review", current.draft.skills[0]);
    try std.testing.expectEqualStrings("", initial.draft.text);
}

test "draft prepare borrows unchanged content and commit transfers ownership" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();

    const revision = try store.update(0, "submit me", &.{.{
        .blob_id = "image-1",
        .mime_type = "image/jpeg",
        .size = 128,
    }}, &.{"plan"}, null, null);
    try std.testing.expectError(error.DraftConflict, store.prepareConsume(0));
    {
        var prepared = try store.prepareConsume(revision);
        defer prepared.deinit();
        try std.testing.expect(prepared.draft.text.ptr == store.current.draft.text.ptr);
        try std.testing.expectEqual(revision, store.current.draft.revision);
        try std.testing.expectEqualStrings("submit me", store.current.draft.text);
        try prepared.stage();
        var reopened = try Store.open(alloc, session_dir);
        defer reopened.deinit();
        try std.testing.expectEqual(revision, reopened.current.draft.revision);
        try std.testing.expectEqualStrings("submit me", reopened.current.draft.text);
    }
    var prepared = try store.prepareConsume(revision);
    defer prepared.deinit();
    try prepared.stage();
    const authority = try store.persistPreparedConsume(&prepared);
    try std.testing.expect(authority.persistence_error == null);
    var submitted = store.commitConsume(authority);
    defer submitted.deinit();
    try std.testing.expectEqual(revision, submitted.draft.revision);
    try std.testing.expectEqualStrings("submit me", submitted.draft.text);
    try std.testing.expectEqualStrings("image-1", submitted.draft.attachments[0].blob_id);
    try std.testing.expect(submitted.draft.attachments[0].name == null);
    try std.testing.expectEqualStrings("plan", submitted.draft.skills[0]);

    var cleared = try store.snapshot(alloc);
    defer cleared.deinit();
    try std.testing.expectEqual(revision + 1, cleared.draft.revision);
    try std.testing.expectEqualStrings("", cleared.draft.text);
    try std.testing.expectEqual(@as(usize, 0), cleared.draft.attachments.len);
    try std.testing.expectEqual(@as(usize, 0), cleared.draft.skills.len);
    try std.testing.expectError(error.DraftConflict, store.prepareConsume(revision));
}

test "draft content and consumed revision survive reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);

    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(0, "saved\n\"draft\"", &.{.{
            .blob_id = "persistent-blob",
            .mime_type = "image/png",
            .size = 512,
            .name = "saved.png",
        }}, &.{ "review", "debug" }, null, null);
    }
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        var recovered = try store.snapshot(alloc);
        defer recovered.deinit();
        try std.testing.expectEqual(@as(u64, 1), recovered.draft.revision);
        try std.testing.expectEqualStrings("saved\n\"draft\"", recovered.draft.text);
        try std.testing.expectEqualStrings("persistent-blob", recovered.draft.attachments[0].blob_id);
        try std.testing.expectEqualStrings("image/png", recovered.draft.attachments[0].mime_type);
        try std.testing.expectEqual(@as(u64, 512), recovered.draft.attachments[0].size);
        try std.testing.expectEqualStrings("saved.png", recovered.draft.attachments[0].name.?);
        try std.testing.expectEqual(@as(usize, 2), recovered.draft.skills.len);
        try std.testing.expectEqualStrings("review", recovered.draft.skills[0]);
        try std.testing.expectEqualStrings("debug", recovered.draft.skills[1]);
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        try prepared.stage();
        var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
        defer consumed.deinit();
    }
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        var recovered = try store.snapshot(alloc);
        defer recovered.deinit();
        try std.testing.expectEqual(@as(u64, 2), recovered.draft.revision);
        try std.testing.expectEqualStrings("", recovered.draft.text);
        try std.testing.expectEqual(@as(usize, 0), recovered.draft.attachments.len);
        try std.testing.expectEqual(@as(usize, 0), recovered.draft.skills.len);
        try std.testing.expectError(error.DraftConflict, store.prepareConsume(1));
    }
}

test "draft image append preserves current text skills and attachments" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(0, "current text", &.{.{
            .blob_id = "first",
            .mime_type = "image/png",
            .size = 8,
        }}, &.{"review"}, null, null);
        try std.testing.expectEqual(@as(u64, 2), try store.attachImage(.{
            .blob_id = "second",
            .mime_type = "image/jpeg",
            .size = 16,
            .name = "pasted.jpg",
        }));
        try std.testing.expectError(error.DraftConflict, store.update(1, "stale", &.{}, &.{}, null, null));
    }
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 2), current.draft.revision);
    try std.testing.expectEqualStrings("current text", current.draft.text);
    try std.testing.expectEqualStrings("review", current.draft.skills[0]);
    try std.testing.expectEqual(@as(usize, 2), current.draft.attachments.len);
    try std.testing.expectEqualStrings("first", current.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("second", current.draft.attachments[1].blob_id);
    try std.testing.expectEqualStrings("pasted.jpg", current.draft.attachments[1].name.?);
}

test "draft open propagates corrupt JSON and unsafe storage errors" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "draft.json", .data = "not JSON" });
    try std.testing.expectError(error.SyntaxError, Store.open(alloc, session_dir));
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "draft.json", .data = "{}" });
    try std.testing.expectError(error.MissingField, Store.open(alloc, session_dir));
    try tmp.dir.deleteFile(io_mod.getIo(), "draft.json");
    try tmp.dir.createDir(io_mod.getIo(), "draft.json", io_mod.private_dir_permissions);
    try std.testing.expectError(error.DurablePathUnsafe, Store.open(alloc, session_dir));
}

test "draft persistence failure does not advance the in-memory revision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();
    try tmp.dir.createDir(io_mod.getIo(), "draft.json", io_mod.private_dir_permissions);
    try std.testing.expectError(error.DurablePathUnsafe, store.update(0, "not persisted", &.{}, &.{}, null, null));
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 0), current.draft.revision);
    try std.testing.expectEqualStrings("", current.draft.text);
}

test "draft consume allocation failures preserve exact content revision and durable bytes" {
    const Case = struct {
        fn run(failing: Allocator, durable: bool) !void {
            const alloc = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
            defer alloc.free(session_dir);
            var store = if (durable) try Store.open(alloc, session_dir) else Store.initMemory(alloc);
            defer store.deinit();
            _ = try store.update(0, "retain on OOM", &.{.{ .blob_id = "image", .mime_type = "image/png", .size = 42, .name = "paste.png" }}, &.{"review"}, null, null);
            const before = if (durable) try tmp.dir.readFileAlloc(io_mod.getIo(), draft_file, alloc, .unlimited) else null;
            defer if (before) |bytes| alloc.free(bytes);
            const original = store.current.draft;
            store.alloc = failing;
            defer store.alloc = alloc;
            errdefer {
                std.testing.expectEqual(original.revision, store.current.draft.revision) catch @panic("revision changed on allocation failure");
                std.testing.expect(original.text.ptr == store.current.draft.text.ptr) catch @panic("draft replaced on allocation failure");
                std.testing.expectEqualStrings("retain on OOM", store.current.draft.text) catch @panic("draft text lost");
                std.testing.expectEqualStrings("image", store.current.draft.attachments[0].blob_id) catch @panic("draft attachment lost");
                std.testing.expectEqualStrings("review", store.current.draft.skills[0]) catch @panic("draft skill lost");
                if (before) |bytes| {
                    const after = tmp.dir.readFileAlloc(io_mod.getIo(), draft_file, alloc, .unlimited) catch @panic("draft file lost");
                    defer alloc.free(after);
                    std.testing.expectEqualSlices(u8, bytes, after) catch @panic("draft bytes changed on allocation failure");
                }
            }
            var prepared = try store.prepareConsume(1);
            defer prepared.deinit();
            var admission = try prepared.copy(failing);
            defer admission.deinit();
            try prepared.stage();
            var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
            defer consumed.deinit();
            try std.testing.expectEqual(@as(u64, 2), store.current.draft.revision);
            try std.testing.expectEqualStrings("", store.current.draft.text);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{true});
}

test "concurrent draft updates admit exactly one matching base revision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();

    const Attempt = struct {
        store: *Store,
        text: []const u8,
        revision: u64 = 0,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.revision = self.store.update(0, self.text, &.{}, &.{}, null, null) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var first = Attempt{ .store = &store, .text = "first" };
    var second = Attempt{ .store = &store, .text = "second" };
    const first_thread = try std.Thread.spawn(.{}, Attempt.run, .{&first});
    const second_thread = std.Thread.spawn(.{}, Attempt.run, .{&second}) catch |err| {
        first_thread.join();
        return err;
    };
    first_thread.join();
    second_thread.join();

    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 1), current.draft.revision);
    if (first.failure) |err| {
        try std.testing.expect(err == error.DraftConflict);
        try std.testing.expect(second.failure == null);
        try std.testing.expectEqual(@as(u64, 1), second.revision);
        try std.testing.expectEqualStrings("second", current.draft.text);
    } else {
        try std.testing.expect(second.failure != null);
        try std.testing.expect(second.failure.? == error.DraftConflict);
        try std.testing.expectEqual(@as(u64, 1), first.revision);
        try std.testing.expectEqualStrings("first", current.draft.text);
    }
}

test "draft restore persists the untouched consumed content at a new revision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(0, "cancelled prompt", &.{.{
            .blob_id = "restore-image",
            .mime_type = "image/png",
            .size = 42,
            .name = "restore.png",
        }}, &.{"review"}, null, null);
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        try prepared.stage();
        var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
        defer consumed.deinit();
        var restored = (try store.restore(alloc, consumed.draft)) orelse return error.TestExpectedEqual;
        defer restored.deinit();
        try std.testing.expectEqual(@as(u64, 3), restored.draft.revision);
        try std.testing.expectEqualStrings("cancelled prompt", restored.draft.text);
        try std.testing.expectEqual(@as(usize, 1), restored.draft.attachments.len);
        try std.testing.expectEqualStrings("restore-image", restored.draft.attachments[0].blob_id);
        try std.testing.expectEqualStrings("image/png", restored.draft.attachments[0].mime_type);
        try std.testing.expectEqual(@as(u64, 42), restored.draft.attachments[0].size);
        try std.testing.expectEqualStrings("restore.png", restored.draft.attachments[0].name.?);
        try std.testing.expectEqualStrings("review", restored.draft.skills[0]);
        try std.testing.expect((try store.restore(alloc, consumed.draft)) == null);
    }
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();
    var recovered = try store.snapshot(alloc);
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 3), recovered.draft.revision);
    try std.testing.expectEqualStrings("cancelled prompt", recovered.draft.text);
    try std.testing.expectEqualStrings("restore-image", recovered.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("review", recovered.draft.skills[0]);
}

test "draft restore never overwrites intervening edits even when emptied" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(0, "submitted prompt", &.{}, &.{}, null, null);
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        try prepared.stage();
        var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
        defer consumed.deinit();
        _ = try store.update(2, "newer window edit", &.{}, &.{"debug"}, null, null);
        try std.testing.expect((try store.restore(alloc, consumed.draft)) == null);
        var current = try store.snapshot(alloc);
        defer current.deinit();
        try std.testing.expectEqual(@as(u64, 3), current.draft.revision);
        try std.testing.expectEqualStrings("newer window edit", current.draft.text);
        try std.testing.expectEqualStrings("debug", current.draft.skills[0]);

        _ = try store.update(3, "", &.{}, &.{}, null, null);
        try std.testing.expect((try store.restore(alloc, consumed.draft)) == null);
        var cleared = try store.snapshot(alloc);
        defer cleared.deinit();
        try std.testing.expectEqual(@as(u64, 4), cleared.draft.revision);
        try std.testing.expectEqualStrings("", cleared.draft.text);
        try std.testing.expectEqual(@as(usize, 0), cleared.draft.attachments.len);
        try std.testing.expectEqual(@as(usize, 0), cleared.draft.skills.len);
    }
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();
    var recovered = try store.snapshot(alloc);
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 4), recovered.draft.revision);
    try std.testing.expectEqualStrings("", recovered.draft.text);
}

test "draft restore return allocation failure leaves consumed state unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    var store = try Store.open(alloc, session_dir);
    defer store.deinit();
    _ = try store.update(0, "restore after OOM", &.{}, &.{}, null, null);
    var prepared = try store.prepareConsume(1);
    defer prepared.deinit();
    try prepared.stage();
    var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
    defer consumed.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, store.restore(failing.allocator(), consumed.draft));
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 2), current.draft.revision);
    try std.testing.expectEqualStrings("", current.draft.text);
    var restored = (try store.restore(alloc, consumed.draft)) orelse return error.TestExpectedEqual;
    defer restored.deinit();
    try std.testing.expectEqual(@as(u64, 3), restored.draft.revision);
    try std.testing.expectEqualStrings("restore after OOM", restored.draft.text);
}

test "in-memory drafts enforce revisions consume and cancellation restoration" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    try std.testing.expect(store.dir == null);
    try std.testing.expectEqual(@as(u64, 1), try store.update(0, "restricted prompt", &.{}, &.{"skill"}, null, null));
    try std.testing.expectError(error.DraftConflict, store.update(0, "stale", &.{}, &.{}, null, null));
    var prepared = try store.prepareConsume(1);
    defer prepared.deinit();
    try prepared.stage();
    var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
    defer consumed.deinit();
    var restored = (try store.restore(alloc, consumed.draft)).?;
    defer restored.deinit();
    try std.testing.expectEqualStrings("restricted prompt", restored.draft.text);
    try std.testing.expectEqual(@as(u64, 3), restored.draft.revision);
    try std.testing.expectEqualStrings("skill", restored.draft.skills[0]);
    _ = try store.update(3, "newer input", &.{}, &.{}, null, null);
    try std.testing.expect((try store.restore(alloc, consumed.draft)) == null);
}

test "concurrent typists rebase stale updates onto the conflict draft and lose no characters" {
    const draft_merge = @import("../input/draft_merge.zig");
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    // Two clients synced at "ab" type at once; B's update lands first.
    const base_revision = try store.update(0, "ab", &.{}, &.{}, null, null);
    _ = try store.update(base_revision, "abWXYZ", &.{}, &.{}, null, null);
    try std.testing.expectError(error.DraftConflict, store.update(base_revision, "abcdefgh", &.{}, &.{}, null, null));
    var current = try store.snapshot(alloc);
    defer current.deinit();
    // A rebases its text on the conflict data and retries at that revision.
    const edit = draft_merge.rebase("ab", "abcdefgh", current.draft.text).?;
    const local = "abcdefgh";
    const merged = try std.mem.concat(alloc, u8, &.{ local[0..edit.start], edit.inserted, local[edit.end..] });
    defer alloc.free(merged);
    _ = try store.update(current.draft.revision, merged, &.{}, &.{}, null, null);
    var final = try store.snapshot(alloc);
    defer final.deinit();
    try std.testing.expectEqualStrings("abWXYZcdefgh", final.draft.text);
    try std.testing.expectEqual(@as(u64, 3), final.draft.revision);
}

test "draft store remembers the consumed revision so a duplicate submit is not a newer edit" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    const revision = try store.update(0, "race submit", &.{}, &.{}, null, null);
    try std.testing.expect(!store.wasConsumed(revision));
    var prepared = try store.prepareConsume(revision);
    defer prepared.deinit();
    try prepared.stage();
    var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
    defer consumed.deinit();
    try std.testing.expect(store.wasConsumed(revision));
    try std.testing.expectError(error.DraftConflict, store.prepareConsume(revision));
    _ = try store.update(revision + 1, "edited after", &.{}, &.{}, null, null);
    try std.testing.expect(store.wasConsumed(revision));
    try std.testing.expect(!store.wasConsumed(revision + 1));
}

test "draft consume durability uncertainty retains blob union until reopened draft establishes actual owners" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const blob_dir = try std.fs.path.join(alloc, &.{ root, "blobs" });
    defer alloc.free(blob_dir);
    var blobs = try queries.BlobStore.open(alloc, blob_dir, .{});
    defer blobs.deinit();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &digest, .{});
    const sha256 = std.fmt.bytesToHex(digest, .lower);
    const id = try alloc.dupe(u8, try blobs.put(17, "image/png", null, 3, &sha256));
    defer alloc.free(id);
    try blobs.chunk(17, id, 0, "YWJj");
    const Fault = struct {
        fn syncDir(_: ?*anyopaque, _: std.Io.Dir) !void {
            return error.DraftOwnerAfterRename;
        }
    };
    {
        var store = try Store.open(alloc, root);
        defer store.deinit();
        try store.bindBlobs(&blobs, "owner-uncertain-session");
        var borrowed = try blobs.borrow(id);
        defer borrowed.deinit();
        _ = try store.attachImage(borrowed.ref);
        store.durable_ops = .{ .sync_dir = Fault.syncDir };
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        var original = try prepared.copy(alloc);
        defer original.deinit();
        try prepared.stage();
        const authority = try store.persistPreparedConsume(&prepared);
        try std.testing.expectEqual(error.DurableReplacePostRenameFailed, authority.persistence_error.?);
        var consumed = store.commitConsume(authority);
        defer consumed.deinit();
        try std.testing.expect(store.indeterminate);
        try blobs.closeConnection(17);
        var retained = try blobs.getVerified(alloc, id);
        defer retained.deinit(alloc);
        try std.testing.expectEqualStrings("abc", retained.bytes);
    }
    var reopened = try Store.open(alloc, root);
    defer reopened.deinit();
    var actual = try reopened.snapshot(alloc);
    defer actual.deinit();
    try std.testing.expectEqual(@as(u64, 2), actual.draft.revision);
    try std.testing.expectEqual(@as(usize, 0), actual.draft.attachments.len);
    try reopened.bindBlobs(&blobs, "owner-uncertain-session");
    try std.testing.expectError(error.BlobNotFound, blobs.getVerified(alloc, id));
}

test "draft blob binding preserves unavailable restored attachment metadata" {
    const alloc = std.testing.allocator;
    var blobs = queries.BlobStore.init(alloc);
    defer blobs.deinit();
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, "keep unavailable input", &.{.{ .blob_id = "blob-dead", .mime_type = "image/png", .size = 42, .name = "unavailable.png" }}, &.{}, null, null);
    try store.bindBlobs(&blobs, "preserved-draft-session");
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 1), current.draft.revision);
    try std.testing.expectEqualStrings("keep unavailable input", current.draft.text);
    try std.testing.expectEqual(@as(usize, 1), current.draft.attachments.len);
    try std.testing.expectEqualStrings("blob-dead", current.draft.attachments[0].blob_id);
    try std.testing.expectEqualStrings("unavailable.png", current.draft.attachments[0].name.?);
}

test "draft update wire spans survive snapshot copy consume restore and reopen" {
    const alloc = std.testing.allocator;
    const json =
        \\{"base_revision":0,"text":"界 [Image #7] literal [Image #7]","attachments":[{"blob_id":"span-image","mime_type":"image/png","size":42,"name":"span.png","span":{"start":4,"end":14}}],"skills":["review"]}
    ;
    const wire = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer wire.deinit();
    const update = try parseUpdate(alloc, wire.value);
    defer update.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(update.value.base_revision, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths);
        var snapshot = try store.snapshot(alloc);
        defer snapshot.deinit();
        var original = try snapshot.dupeOriginal(alloc);
        defer original.deinit();
        try std.testing.expectEqual(AttachmentSpan{ .start = 4, .end = 14 }, original.draft.attachments[0].span.?);
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try std.json.Stringify.value(snapshot.draft, .{ .emit_null_optional_fields = false }, &encoded.writer);
        const decoded = try std.json.parseFromSlice(Draft, alloc, encoded.written(), .{});
        defer decoded.deinit();
        try std.testing.expectEqual(AttachmentSpan{ .start = 4, .end = 14 }, decoded.value.attachments[0].span.?);
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        var accepted = try prepared.copy(alloc);
        defer accepted.deinit();
        try std.testing.expectEqual(original.draft.attachments[0].span, accepted.draft.attachments[0].span);
        try prepared.stage();
        var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
        defer consumed.deinit();
        var restored = (try store.restore(alloc, consumed.draft)).?;
        defer restored.deinit();
        try std.testing.expectEqual(original.draft.attachments[0].span, restored.draft.attachments[0].span);
    }
    var reopened = try Store.open(alloc, session_dir);
    defer reopened.deinit();
    var snapshot = try reopened.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(update.value.text, snapshot.draft.text);
    try std.testing.expectEqual(AttachmentSpan{ .start = 4, .end = 14 }, snapshot.draft.attachments[0].span.?);
}

test "draft update rejects malformed span wire values as invalid params" {
    const alloc = std.testing.allocator;
    const invalid = [_][]const u8{
        "{}",                         "[]",                        "true",                             "1",                       "{\"start\":0}",            "{\"start\":\"0\",\"end\":10}",
        "{\"start\":0.0,\"end\":10}", "{\"start\":-1,\"end\":10}", "{\"start\":0,\"end\":4294967296}", "{\"start\":0,\"end\":0}", "{\"start\":10,\"end\":0}", "{\"start\":0,\"end\":99}",
        "{\"start\":0,\"end\":9}",
    };
    for (invalid) |span| {
        const wire = try std.fmt.allocPrint(alloc, "{{\"base_revision\":0,\"text\":\"[Image #1]\",\"attachments\":[{{\"blob_id\":\"image\",\"mime_type\":\"image/png\",\"size\":42,\"span\":{s}}}],\"skills\":[]}}", .{span});
        defer alloc.free(wire);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, wire, .{});
        defer parsed.deinit();
        if (parseUpdate(alloc, parsed.value)) |update| {
            defer update.deinit();
            var store = Store.initMemory(alloc);
            defer store.deinit();
            try std.testing.expectError(error.InvalidParams, store.update(update.value.base_revision, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths));
        } else |err| try std.testing.expectEqual(error.InvalidParams, err);
    }
}

test "draft spans reject invalid ranges and changed text without moving metadata" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    const text = "界 [Image #1] [Image #1]";
    const invalid = [_]AttachmentSpan{
        .{ .start = 4, .end = 4 },  .{ .start = 14, .end = 4 }, .{ .start = 4, .end = 99 },
        .{ .start = 1, .end = 14 }, .{ .start = 4, .end = 13 }, .{ .start = 3, .end = 14 },
    };
    for (invalid) |span| try std.testing.expectError(error.InvalidParams, store.update(0, text, &.{.{ .blob_id = "image", .mime_type = "image/png", .size = 42, .span = span }}, &.{}, null, null));
    const attachment: BlobRef = .{ .blob_id = "image", .mime_type = "image/png", .size = 42, .span = .{ .start = 4, .end = 14 } };
    try std.testing.expectError(error.InvalidParams, store.update(0, text, &.{ attachment, attachment }, &.{}, null, null));
    _ = try store.update(0, text, &.{attachment}, &.{}, null, null);
    try std.testing.expectError(error.InvalidParams, store.update(1, "prefix 界 [Image #1] [Image #1]", &.{attachment}, &.{}, null, null));
    var snapshot = try store.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(u64, 1), snapshot.draft.revision);
    try std.testing.expectEqualStrings(text, snapshot.draft.text);
    try std.testing.expectEqual(attachment.span, snapshot.draft.attachments[0].span);
}

test "queued restoration rewrites only declared image spans and rebases newer spans" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, "[Image #1]", &.{.{ .blob_id = "new", .mime_type = "image/png", .size = 1, .span = .{ .start = 0, .end = 10 } }}, &.{}, null, null);
    const outcome = (try store.restoreQueued(alloc, &.{.{
        .text = "[Image #7] [Image #7] [Image #x]",
        .attachments = &.{.{ .blob_id = "queued", .mime_type = "image/png", .size = 1, .span = .{ .start = 11, .end = 21 } }},
    }})).?;
    var restored = outcome.snapshot;
    defer restored.deinit();
    try std.testing.expectEqualStrings("[Image #7] [Image #2] [Image #x]\n\n[Image #1]", restored.draft.text);
    try std.testing.expectEqual(AttachmentSpan{ .start = 34, .end = 44 }, restored.draft.attachments[0].span.?);
    try std.testing.expectEqual(AttachmentSpan{ .start = 11, .end = 21 }, restored.draft.attachments[1].span.?);
}

test "queued restoration retains legacy ordinal fallback for repeated placeholders" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.attachImage(.{ .blob_id = "new", .mime_type = "image/png", .size = 1 });
    const outcome = (try store.restoreQueued(alloc, &.{.{
        .text = "[Image #1] [Image #1] [Image #x]",
        .attachments = &.{.{ .blob_id = "queued", .mime_type = "image/png", .size = 1 }},
    }})).?;
    var restored = outcome.snapshot;
    defer restored.deinit();
    try std.testing.expectEqualStrings("[Image #2] [Image #2] [Image #x]", restored.draft.text);
    try std.testing.expect(restored.draft.attachments[1].span == null);
}

test "draft update accepts legacy missing and null spans without inferring offsets" {
    const alloc = std.testing.allocator;
    const json =
        \\{"base_revision":0,"text":"[Image #1] [Image #1]","attachments":[{"blob_id":"first","mime_type":"image/png","size":1},{"blob_id":"second","mime_type":"image/png","size":1,"span":null}],"skills":[]}
    ;
    const wire = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer wire.deinit();
    const update = try parseUpdate(alloc, wire.value);
    defer update.deinit();
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths);
    var snapshot = try store.snapshot(alloc);
    defer snapshot.deinit();
    for (snapshot.draft.attachments) |attachment| try std.testing.expect(attachment.span == null);
}

test "queued restoration rebases unsorted spans through changing image id widths" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    const image: BlobRef = .{ .blob_id = "current", .mime_type = "image/png", .size = 1 };
    _ = try store.update(0, "", &([_]BlobRef{image} ** 9), &.{}, null, null);
    const outcome = (try store.restoreQueued(alloc, &.{.{
        .text = "[Image #2][Image #1]",
        .attachments = &.{
            .{ .blob_id = "first", .mime_type = "image/png", .size = 1, .span = .{ .start = 10, .end = 20 } },
            .{ .blob_id = "second", .mime_type = "image/png", .size = 1, .span = .{ .start = 0, .end = 10 } },
        },
    }})).?;
    var restored = outcome.snapshot;
    defer restored.deinit();
    try std.testing.expectEqualStrings("[Image #11][Image #10]", restored.draft.text);
    try std.testing.expectEqual(AttachmentSpan{ .start = 11, .end = 22 }, restored.draft.attachments[9].span.?);
    try std.testing.expectEqual(AttachmentSpan{ .start = 0, .end = 11 }, restored.draft.attachments[10].span.?);
    try validateAttachmentSpans(restored.draft.text, restored.draft.attachments);
}

test "draft reopen rejects invalid persisted spans rather than dropping them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "draft.json", .data = "{\"revision\":1,\"text\":\"[Image #1]\",\"attachments\":[{\"blob_id\":\"image\",\"mime_type\":\"image/png\",\"size\":1,\"span\":{\"start\":0,\"end\":9}}],\"skills\":[]}" });
    try std.testing.expectError(error.InvalidParams, Store.open(alloc, session_dir));
}

test "draft skill token wire metadata validates exact UTF8 spans and survives owned snapshots" {
    const alloc = std.testing.allocator;
    const wire = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"base_revision":0,"text":"界 $review $review [Image #2]","attachments":[{"blob_id":"image","mime_type":"image/png","size":1,"span":{"start":20,"end":30}}],"skills":["review"],"skill_tokens":[{"start":12,"end":19,"name":"review","path":"/workspace/.reirin/skills/review/SKILL.md","display_source":"workspace_reirin","owns_trailing_separator":true}]}
    , .{});
    defer wire.deinit();
    const update = try parseUpdate(alloc, wire.value);
    defer update.deinit();
    var store = Store.initMemory(alloc);
    defer store.deinit();
    _ = try store.update(0, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths);
    var snapshot = try store.snapshot(alloc);
    defer snapshot.deinit();
    const token = snapshot.draft.skill_tokens.?[0];
    try std.testing.expectEqual(@as(u32, 12), token.start);
    try std.testing.expectEqualStrings("review", token.name);
    try std.testing.expectEqualStrings("/workspace/.reirin/skills/review/SKILL.md", token.path);
    try std.testing.expectEqual(@as(?@import("../skills/skill_contract.zig").SkillSource, .workspace_reirin), token.display_source);
    try std.testing.expect(token.owns_trailing_separator);
    const invalid = [_]SkillToken{
        .{ .start = 1, .end = 11, .name = "review", .path = "" },
        .{ .start = 4, .end = 4, .name = "review", .path = "" },
        .{ .start = 4, .end = 99, .name = "review", .path = "" },
        .{ .start = 4, .end = 11, .name = "other", .path = "" },
        .{ .start = 4, .end = 11, .name = "", .path = "" },
    };
    for (invalid) |bad| try std.testing.expectError(error.InvalidParams, store.update(1, update.value.text, update.value.attachments, update.value.skills, &.{bad}, update.value.skill_paths));
    try std.testing.expectError(error.InvalidParams, store.update(1, update.value.text, update.value.attachments, update.value.skills, &.{ token, token }, update.value.skill_paths));
    try std.testing.expectError(error.InvalidParams, store.update(1, "$[Image #2]", &.{.{ .blob_id = "image", .mime_type = "image/png", .size = 1, .span = .{ .start = 1, .end = 11 } }}, &.{}, &.{.{ .start = 0, .end = 11, .name = "[Image #2]", .path = "" }}, null));
    try std.testing.expectEqual(@as(u64, 1), store.current.draft.revision);
}

test "draft skill tokens reject malformed wire offsets as invalid params" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "{}", "true", "[null]", "[{\"start\":0.0,\"end\":7,\"name\":\"review\",\"path\":\"\"}]", "[{\"start\":-1,\"end\":7,\"name\":\"review\",\"path\":\"\"}]" }) |tokens| {
        const json = try std.fmt.allocPrint(alloc, "{{\"base_revision\":0,\"text\":\"$review\",\"attachments\":[],\"skills\":[],\"skill_tokens\":{s}}}", .{tokens});
        defer alloc.free(json);
        const value = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectError(error.InvalidParams, parseUpdate(alloc, value.value));
    }
}

test "draft skill paths roundtrip through wire snapshots consume restore and persistence" {
    const alloc = std.testing.allocator;
    const json =
        \\{"base_revision":0,"text":"$review","attachments":[],"skills":["review"],"skill_tokens":[{"start":0,"end":7,"name":"review","path":"/display/only"}],"skill_paths":[{"name":"REVIEW","path":"/selected/review/SKILL.md"}]}
    ;
    const wire = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer wire.deinit();
    const update = try parseUpdate(alloc, wire.value);
    defer update.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(session_dir);
    {
        var store = try Store.open(alloc, session_dir);
        defer store.deinit();
        _ = try store.update(0, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths);
        var snapshot = try store.snapshot(alloc);
        defer snapshot.deinit();
        try std.testing.expect(snapshot.draft.skill_paths.?[0].path.ptr != update.value.skill_paths.?[0].path.ptr);
        var original = try snapshot.dupeOriginal(alloc);
        defer original.deinit();
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try std.json.Stringify.value(original.draft, .{ .emit_null_optional_fields = false }, &encoded.writer);
        const decoded = try std.json.parseFromSlice(Draft, alloc, encoded.written(), .{});
        defer decoded.deinit();
        try std.testing.expectEqualStrings("REVIEW", decoded.value.skill_paths.?[0].name);
        try std.testing.expectEqualStrings("/selected/review/SKILL.md", decoded.value.skill_paths.?[0].path);
        try std.testing.expectEqualStrings("/display/only", decoded.value.skill_tokens.?[0].path);
        var prepared = try store.prepareConsume(1);
        defer prepared.deinit();
        var accepted = try prepared.copy(alloc);
        defer accepted.deinit();
        try std.testing.expectEqualStrings("/selected/review/SKILL.md", accepted.draft.skill_paths.?[0].path);
        try prepared.stage();
        var consumed = store.commitConsume(try store.persistPreparedConsume(&prepared));
        defer consumed.deinit();
        var restored = (try store.restore(alloc, consumed.draft)).?;
        defer restored.deinit();
        try std.testing.expectEqualStrings("/selected/review/SKILL.md", restored.draft.skill_paths.?[0].path);
    }
    var reopened = try Store.open(alloc, session_dir);
    defer reopened.deinit();
    var restored = try reopened.snapshot(alloc);
    defer restored.deinit();
    try std.testing.expectEqualStrings("REVIEW", restored.draft.skill_paths.?[0].name);
    try std.testing.expectEqualStrings("/selected/review/SKILL.md", restored.draft.skill_paths.?[0].path);
}

test "draft skill paths reject malformed unselected relative and oversized selections" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "{}", "true", "[null]", "[{\"name\":1,\"path\":\"/skill\"}]", "[{\"name\":\"review\"}]" }) |paths| {
        const json = try std.fmt.allocPrint(alloc, "{{\"base_revision\":0,\"text\":\"\",\"attachments\":[],\"skills\":[\"review\"],\"skill_paths\":{s}}}", .{paths});
        defer alloc.free(json);
        const wire = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer wire.deinit();
        try std.testing.expectError(error.InvalidParams, parseUpdate(alloc, wire.value));
    }
    var store = Store.initMemory(alloc);
    defer store.deinit();
    for ([_]SkillPath{
        .{ .name = "review", .path = "relative/SKILL.md" },
        .{ .name = "review", .path = "" },
        .{ .name = "review", .path = "/skill\x00.md" },
        .{ .name = "other", .path = "/skill/SKILL.md" },
    }) |binding| try std.testing.expectError(error.InvalidParams, store.update(0, "", &.{}, &.{"review"}, null, &.{binding}));
    const limit = @import("../session/session_codec.zig").max_recovery_skill_bindings;
    const oversized = try alloc.alloc(SkillPath, limit + 1);
    defer alloc.free(oversized);
    @memset(oversized, .{ .name = "review", .path = "/skill/SKILL.md" });
    try std.testing.expectError(error.InvalidParams, store.update(0, "", &.{}, &.{"review"}, null, oversized));
    try std.testing.expectEqual(@as(u64, 0), store.current.draft.revision);
    _ = try store.update(0, "", &.{}, &.{"review"}, null, oversized[0..limit]);
    try std.testing.expectEqual(limit, store.current.draft.skill_paths.?.len);
}

test "queued draft skill paths merge distinct bindings without promoting display token paths" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    const token: SkillToken = .{ .start = 0, .end = 7, .name = "review", .path = "/display/only" };
    _ = try store.update(0, "$review", &.{}, &.{"review"}, &.{token}, null);
    try std.testing.expect(store.current.draft.skill_paths == null);
    _ = try store.update(1, "$review", &.{}, &.{"review"}, &.{token}, &.{});
    try std.testing.expectEqual(@as(usize, 0), store.current.draft.skill_paths.?.len);
    _ = try store.update(2, "$review", &.{}, &.{"review"}, &.{token}, &.{.{ .name = "review", .path = "/current/SKILL.md" }});
    const outcome = (try store.restoreQueued(alloc, &.{
        .{ .text = "first", .skills = &.{"review"}, .skill_paths = &.{.{ .name = "REVIEW", .path = "/first/SKILL.md" }} },
        .{ .text = "second", .skills = &.{"review"}, .skill_paths = &.{ .{ .name = "review", .path = "/first/SKILL.md" }, .{ .name = "review", .path = "/second/SKILL.md" } } },
    })).?;
    var restored = outcome.snapshot;
    defer restored.deinit();
    try std.testing.expectEqualStrings("first\n\nsecond\n\n$review", restored.draft.text);
    const paths = restored.draft.skill_paths.?;
    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("REVIEW", paths[0].name);
    try std.testing.expectEqualStrings("/first/SKILL.md", paths[0].path);
    try std.testing.expectEqualStrings("/second/SKILL.md", paths[1].path);
    try std.testing.expectEqualStrings("/current/SKILL.md", paths[2].path);
    try std.testing.expectEqualStrings("/display/only", restored.draft.skill_tokens.?[0].path);
}

test "queued skill tokens rebase through image id width changes and current prefix" {
    const alloc = std.testing.allocator;
    var store = Store.initMemory(alloc);
    defer store.deinit();
    const image: BlobRef = .{ .blob_id = "current", .mime_type = "image/png", .size = 1 };
    _ = try store.update(0, "$keep", &([_]BlobRef{image} ** 9), &.{"keep"}, &.{.{ .start = 0, .end = 5, .name = "keep", .path = "/display/keep" }}, null);
    const outcome = (try store.restoreQueued(alloc, &.{.{
        .text = "[Image #1] $review",
        .attachments = &.{.{ .blob_id = "queued", .mime_type = "image/png", .size = 1, .span = .{ .start = 0, .end = 10 } }},
        .skills = &.{"review"},
        .skill_tokens = &.{.{ .start = 11, .end = 18, .name = "review", .path = "/display/review" }},
    }})).?;
    var restored = outcome.snapshot;
    defer restored.deinit();
    try std.testing.expectEqualStrings("[Image #10] $review\n\n$keep", restored.draft.text);
    const tokens = restored.draft.skill_tokens.?;
    try std.testing.expectEqual(@as(u32, 12), tokens[0].start);
    try std.testing.expectEqual(@as(u32, 19), tokens[0].end);
    try std.testing.expectEqual(@as(u32, 21), tokens[1].start);
    try std.testing.expectEqual(@as(u32, 26), tokens[1].end);
    try validateSkillTokens(restored.draft.text, restored.draft.attachments, restored.draft.skills, tokens);
    try std.testing.expectError(error.InvalidParams, store.update(restored.draft.revision, "$other", &.{}, &.{"review"}, &.{.{ .start = 0, .end = 6, .name = "other", .path = "/display/only" }}, null));
}
