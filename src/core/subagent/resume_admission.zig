const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const child_state = @import("child_state.zig");
const io_mod = @import("../shared/io.zig");
const session = @import("../session/session.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const session_discovery = @import("../session/session_discovery.zig");
const catalog_cache = @import("../session/session_catalog_cache.zig");
const session_summary_codec = @import("../session/session_summary_codec.zig");
const otel = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

pub const ActionableContinuation = struct {
    updated_at_ms: i64,
    id: []u8,

    pub fn deinit(self: *ActionableContinuation, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        self.* = undefined;
    }

    pub fn view(self: ActionableContinuation) session_store.ResumableSessionContinuation {
        return .{ .updated_at_ms = self.updated_at_ms, .id = self.id };
    }
};

pub const ActionableSessionCatalog = struct {
    summaries: std.ArrayList(session_store.SessionSummary) = .empty,

    pub fn deinit(self: *ActionableSessionCatalog, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        self.* = undefined;
    }
};

const CatalogRead = struct {
    store: session_store.Store,
    candidates: session_store.CandidateIterator,
    iterator_mutex: std.Io.Mutex = .init,
    active_id: ?[]const u8,
    cancelled: *std.atomic.Value(bool),
    cache: *const catalog_cache.Loaded,
    changed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reused: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn nextId(self: *CatalogRead, alloc: Allocator) !?[]u8 {
        self.iterator_mutex.lockUncancelable(io_mod.getIo());
        defer self.iterator_mutex.unlock(io_mod.getIo());
        return self.candidates.nextId(alloc, self.cancelled);
    }
};

const CatalogWorker = struct {
    read: *CatalogRead,
    alloc: Allocator,
    entries: std.ArrayList(catalog_cache.Entry) = .empty,
    failure: ?anyerror = null,

    fn run(self: *CatalogWorker) void {
        self.readAll() catch |err| {
            self.failure = err;
            self.read.cancelled.store(true, .release);
        };
    }

    fn readAll(self: *CatalogWorker) !void {
        const dir = self.read.store.canonical_root.sessions orelse return;
        while (try self.read.nextId(self.alloc)) |id| {
            defer mem_utils.free(self.alloc, id);
            const before = catalog_cache.fingerprint(dir.dir, id) catch null;
            if (before) |stamp| {
                if (try self.read.cache.reuse(self.alloc, id, stamp)) |value| {
                    var entry = value;
                    errdefer entry.deinit(self.alloc);
                    try self.entries.append(self.alloc, entry);
                    _ = self.read.reused.fetchAdd(1, .monotonic);
                    continue;
                }
            }
            var candidate = self.read.store.readOnlyCandidate(self.alloc, id, self.read.cancelled) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => {
                    session_discovery.logDiscoveryError(.read_only_list, id, err);
                    continue;
                },
            };
            var owned = true;
            defer if (owned) candidate.deinit(self.alloc);
            if (!candidate.summary.hasResumableContent()) {
                candidate.summary.has_managed_children = self.read.store.sessionHasManagedChildren(self.alloc, id) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => false,
                };
            }
            const is_active = if (self.read.active_id) |active| std.mem.eql(u8, id, active) else false;
            if (is_active and !candidate.summary.hasResumableContent()) continue;
            if (self.read.cancelled.load(.acquire)) return error.Cancelled;
            var cacheable = true;
            const managed = if (!candidate.summary.hasResumableContent()) true else child_state.isDiscoveredManagedChildSession(self.read.store, self.alloc, candidate.summary.id, candidate.subagent_child) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // A missing event log is itself fingerprinted state, so the
                // exclusion is as stable as the directory stats and can be cached.
                error.FileNotFound => true,
                else => blk: {
                    cacheable = false;
                    break :blk true;
                },
            };
            const after = if (cacheable) catalog_cache.fingerprint(dir.dir, id) catch null else null;
            const stable = if (before) |a| if (after) |z| std.mem.eql(u8, &a, &z) else false else false;
            var entry = catalog_cache.Entry{
                .fingerprint = if (stable) after else null,
                .value = if (managed) .{ .excluded = try mem_utils.dupe(self.alloc, id) } else .{ .visible = candidate.summary },
            };
            if (!managed) owned = false;
            errdefer entry.deinit(self.alloc);
            try self.entries.append(self.alloc, entry);
            if (stable or self.read.cache.contains(id)) self.read.changed.store(true, .release);
        }
    }
};

pub fn listActionableCatalog(
    store: session_store.Store,
    alloc: Allocator,
    active_id: ?[]const u8,
    cancelled: ?*std.atomic.Value(bool),
    cache_writer: ?*catalog_cache.Writer,
) !ActionableSessionCatalog {
    if (cancelled) |stop| {
        if (stop.load(.acquire)) return error.Cancelled;
    }
    var local_stop = std.atomic.Value(bool).init(false);
    const stop_requested = cancelled orelse &local_stop;
    var cached = try catalog_cache.Loaded.load(std.heap.c_allocator, store.canonical_root.sessions, stop_requested);
    defer cached.deinit(std.heap.c_allocator);
    var read = CatalogRead{ .store = store, .candidates = store.readOnlyCandidates(), .active_id = active_id, .cancelled = stop_requested, .cache = &cached };
    read.changed.store(!cached.present(), .monotonic);
    // Worker storage is independent of the caller's allocator and ends after the merge.
    const worker_alloc = std.heap.c_allocator;
    var workers: [4]CatalogWorker = undefined;
    for (&workers) |*worker| worker.* = .{ .read = &read, .alloc = worker_alloc };
    defer for (&workers) |*worker| {
        for (worker.entries.items) |*entry| entry.deinit(worker_alloc);
        worker.entries.deinit(worker_alloc);
    };
    var threads: [workers.len - 1]?std.Thread = @splat(null);
    errdefer {
        stop_requested.store(true, .release);
        for (&threads) |*handle| {
            if (handle.*) |thread| thread.join();
            handle.* = null;
        }
    }
    for (&threads, workers[1..]) |*handle, *worker| {
        handle.* = try io_mod.spawnThread(.{}, CatalogWorker.run, .{worker});
    }
    workers[0].run();
    for (&threads) |*handle| {
        handle.*.?.join();
        handle.* = null;
    }
    for (workers) |worker| {
        if (worker.failure) |err| {
            if (err != error.Cancelled) return err;
        }
    }
    if (stop_requested.load(.acquire)) return error.Cancelled;
    var entries: std.ArrayList(catalog_cache.Entry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(worker_alloc);
        entries.deinit(worker_alloc);
    }
    for (&workers) |*worker| {
        try entries.appendSlice(worker_alloc, worker.entries.items);
        worker.entries.items.len = 0;
    }
    if (stop_requested.load(.acquire)) return error.Cancelled;
    var catalog: ActionableSessionCatalog = .{};
    errdefer catalog.deinit(alloc);
    var cacheable: usize = 0;
    for (entries.items) |entry| {
        if (stop_requested.load(.acquire)) return error.Cancelled;
        if (entry.fingerprint != null) cacheable += 1;
        switch (entry.value) {
            .visible => |summary| {
                if (active_id) |active| if (std.mem.eql(u8, active, summary.id)) continue;
                var copy = try session_summary_codec.cloneSessionSummary(alloc, summary);
                errdefer copy.deinit(alloc);
                try catalog.summaries.append(alloc, copy);
            },
            .excluded => {},
        }
    }
    if (cache_writer) |writer| {
        if (read.changed.load(.acquire) or cacheable != cached.count()) {
            writer.save(alloc, entries.items, stop_requested) catch |err| {
                if (stop_requested.load(.acquire)) return error.Cancelled;
                otel.log(.warn, "core", .{}, "session catalog cache not saved err={s}", .{@errorName(err)});
            };
        }
    }
    otel.log(.info, "core", .{}, "session catalog cache reused={d} records={d}", .{ read.reused.load(.monotonic), cacheable });
    session_summary_codec.sortSummariesNewestFirst(catalog.summaries.items);
    return catalog;
}

/// Lists one page of visible sessions: native sessions merged with omp rows
/// in listing order (newest first, ties by id) before the workspace filter,
/// continuation, and limit apply, so cursors stay stable across sources.
/// Native `omp-*` mirrors are hidden when their omp row is listed.
pub fn listVisiblePage(
    store: session_store.Store,
    alloc: Allocator,
    scope: session_store.SessionListScope,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    if (limit == 0) return error.InvalidSessionListLimit;
    return listVisibleNativePage(store, alloc, scope, continuation, limit);
}

fn listVisibleNativePage(
    store: session_store.Store,
    alloc: Allocator,
    scope: session_store.SessionListScope,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    var result = session_store.SessionListPage{};
    errdefer result.deinit(alloc);
    var position: ?ActionableContinuation = if (continuation) |value| .{
        .updated_at_ms = value.updated_at_ms,
        .id = try mem_utils.dupe(alloc, value.id),
    } else null;
    defer if (position) |*value| value.deinit(alloc);

    while (result.summaries.items.len < limit) {
        const next = if (position) |value| value.view() else null;
        var page = try store.listSessionPage(
            alloc,
            scope,
            next,
            limit - result.summaries.items.len,
        );
        defer page.deinit(alloc);
        result.skipped_invalid +|= page.skipped_invalid;
        if (page.summaries.items.len == 0) {
            result.has_more = false;
            break;
        }
        for (page.summaries.items) |summary| {
            if (position) |*value| value.deinit(alloc);
            position = .{
                .updated_at_ms = summary.updated_at_ms,
                .id = try mem_utils.dupe(alloc, summary.id),
            };
            if (try isVisibleSession(store, alloc, summary.id)) {
                var cloned = try session_summary_codec.cloneSessionSummary(
                    alloc,
                    summary,
                );
                result.summaries.append(alloc, cloned) catch |err| {
                    cloned.deinit(alloc);
                    return err;
                };
            }
        }
        result.has_more = page.has_more;
        if (!page.has_more) break;
    }
    return result;
}

/// Latest visible native session for this workspace, matching what `resume last` opens.
pub fn latestVisibleWorkspaceSummary(
    store: session_store.Store,
    alloc: Allocator,
) !session_store.SessionSummary {
    var page = try listVisibleNativePage(
        store,
        alloc,
        .current_workspace,
        null,
        1,
    );
    defer page.deinit(alloc);
    if (page.summaries.items.len == 0) {
        if (page.skipped_invalid > 0) return error.NoReadableSessions;
        return error.NoSavedSessions;
    }
    return session_summary_codec.cloneSessionSummary(
        alloc,
        page.summaries.items[0],
    );
}

/// Loads a visible session read-only.
pub fn loadVisibleReadOnlyDetail(
    store: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    options: session_store.ResumeOptions,
) !session_store.ReadOnlyDetail {
    return loadVisibleNativeReadOnlyDetail(store, alloc, session_id, options);
}

fn loadVisibleNativeReadOnlyDetail(
    store: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    options: session_store.ResumeOptions,
) !session_store.ReadOnlyDetail {
    const managed = child_state.hasManagedChildMarker(
        store,
        alloc,
        session_id,
    ) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidSessionId => return err,
        else => return error.SessionNotFound,
    };
    if (managed) return error.SessionNotFound;

    var detail = store.loadReadOnlyAdmissionDetail(alloc, session_id, options) catch |err| switch (err) {
        error.ConversationHistoryUnavailable => return error.SessionNotFound,
        else => return err,
    };
    errdefer detail.deinit(alloc);
    if (detail.state.subagent_child) return error.SessionNotFound;
    return detail;
}

/// Resumes `target` for writing.
pub fn resumeForExternalPrompt(
    store: session_store.Store,
    alloc: Allocator,
    target: session_store.ResumeTarget,
    workspace_root: []const u8,
    options: session_store.ResumeOptions,
) !session_store.LoadedWritableSession {
    return resumeNativeForExternalPrompt(store, alloc, target, workspace_root, options);
}

fn resumeNativeForExternalPrompt(
    store: session_store.Store,
    alloc: Allocator,
    target: session_store.ResumeTarget,
    workspace_root: []const u8,
    options: session_store.ResumeOptions,
) !session_store.LoadedWritableSession {
    switch (target) {
        .id => |session_id| try ensureExternalMarkerAllowed(store, alloc, session_id),
        .last => {},
    }
    var loaded = try store.resumeTargetForWrite(
        alloc,
        target,
        workspace_root,
        options,
    );
    errdefer loaded.deinit(alloc);
    try ensureExternalMarkerAllowed(store, alloc, loaded.active_id);
    try ensureLoadedExternalPromptAllowed(&loaded);
    return loaded;
}

fn isVisibleSession(
    store: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
) !bool {
    return !(child_state.isManagedChildSession(
        store,
        alloc,
        session_id,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    });
}

fn ensureExternalMarkerAllowed(
    store: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
) !void {
    const managed = child_state.hasManagedChildMarker(
        store,
        alloc,
        session_id,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SessionNotFound, error.SessionStoreUnavailable => return,
        else => return err,
    };
    if (managed) return error.OneOffSessionNotResumable;
}

fn ensureLoadedExternalPromptAllowed(
    loaded: *const session_store.LoadedWritableSession,
) !void {
    if (loaded.state.subagent_child) return error.OneOffSessionNotResumable;
}

test "actionable catalog preserves discovery and child visibility" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    const history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("saved request") },
        .assistant = @constCast("saved response"),
    } }};
    for ([_][]const u8{ "public", "private-bit", "private-marker", "empty" }, 0..) |id, index| {
        const durable = session_codec.DurableSessionState{
            .id = @constCast(id),
            .origin_workspace_root = workspace,
            .workspace_root = workspace,
            .created_at_ms = 1,
            .updated_at_ms = @intCast(index + 1),
            .conversation_language = session.ConversationLanguage.literal("en"),
            .history = if (std.mem.eql(u8, id, "empty")) &.{} else @constCast(&history),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
            .subagent_child = std.mem.eql(u8, id, "private-bit"),
        };
        var writable = try store.startWritableSession(alloc, durable);
        writable.deinit(alloc);
    }
    const children = child_state.Store{ .sessions = &store, .parent_id = "public" };
    try children.markChildSession(alloc, "private-marker");
    var stopped = std.atomic.Value(bool).init(false);
    var catalog = try listActionableCatalog(store, alloc, null, &stopped, null);
    defer catalog.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), catalog.summaries.items.len);
    try std.testing.expectEqualStrings("public", catalog.summaries.items[0].id);
    var reference = try store.list(alloc);
    defer session_summary_codec.freeSummaries(alloc, &reference);
    var visible: usize = 0;
    for (reference.items) |summary| {
        if (!summary.hasResumableContent() or !try isVisibleSession(store, alloc, summary.id)) continue;
        try std.testing.expectEqualStrings(summary.id, catalog.summaries.items[visible].id);
        try std.testing.expectEqual(summary.history_len, catalog.summaries.items[visible].history_len);
        try std.testing.expectEqual(summary.updated_at_ms, catalog.summaries.items[visible].updated_at_ms);
        visible += 1;
    }
    try std.testing.expectEqual(catalog.summaries.items.len, visible);
    stopped.store(true, .release);
    try std.testing.expectError(error.Cancelled, listActionableCatalog(store, alloc, null, &stopped, null));
    const AllocationCheck = struct {
        fn run(failing_alloc: Allocator, source: session_store.Store) !void {
            var result = try listActionableCatalog(source, failing_alloc, null, null, null);
            defer result.deinit(failing_alloc);
            try std.testing.expectEqual(@as(usize, 1), result.summaries.items.len);
        }

        fn candidate(failing_alloc: Allocator, source: session_store.Store) !void {
            var result = try source.readOnlyCandidate(failing_alloc, "public", null);
            defer result.deinit(failing_alloc);
            try std.testing.expectEqualStrings("public", result.summary.id);
            try std.testing.expectEqual(@as(?bool, false), result.subagent_child);
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, AllocationCheck.run, .{store});
    try std.testing.checkAllAllocationFailures(alloc, AllocationCheck.candidate, .{store});

    stopped.store(false, .release);
    var writer = (try catalog_cache.Writer.init(store)).?;
    defer writer.deinit();
    var built = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer built.deinit(alloc);
    var reused = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer reused.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), reused.summaries.items.len);
    try std.testing.expectEqualStrings(built.summaries.items[0].id, reused.summaries.items[0].id);
    {
        var changed = try store.resumeForWrite(alloc, "public");
        defer changed.deinit(alloc);
        _ = try changed.renameConversation(alloc, "Changed title");
    }
    var renamed = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer renamed.deinit(alloc);
    try std.testing.expectEqualStrings("Changed title", renamed.summaries.items[0].title.?);
    try io_mod.durableReplaceVerified(alloc, &writer.dir, ".resume-catalog", "truncated cache");
    var repaired = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer repaired.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), repaired.summaries.items.len);
    try std.testing.expectEqualStrings("Changed title", repaired.summaries.items[0].title.?);
    const new_owner = child_state.Store{ .sessions = &store, .parent_id = "parent" };
    try new_owner.markChildSession(alloc, "public");
    var hidden = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer hidden.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), hidden.summaries.items.len);
    var removed = try store.resumeForWrite(alloc, "empty");
    try std.testing.expectEqual(.discarded, store.deleteCommittedSession(alloc, &removed));
    var reconciled = try listActionableCatalog(store, alloc, null, &stopped, &writer);
    defer reconciled.deinit(alloc);
    var saved = try catalog_cache.Loaded.load(alloc, writer.dir, null);
    defer saved.deinit(alloc);
    try std.testing.expect(saved.present());
    try std.testing.expect(!saved.contains("empty"));
    var read_only = try session_store.Store.initReadOnlyFromHome(alloc, home, workspace);
    defer read_only.deinit(alloc);
    try std.testing.expect((try catalog_cache.Writer.init(read_only)) == null);
}

test "actionable catalog refreshes recovery-only sessions without exposing children" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = @constCast("Recover the first request") },
        .assistant_source = @constCast("partial"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    const history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("older request") },
        .assistant = @constCast("saved response"),
    } }};
    for ([_][]const u8{ "older", "recovery", "private-bit", "private-marker" }) |id| {
        const private = std.mem.startsWith(u8, id, "private-");
        var writable = try store.startWritableSession(alloc, .{
            .id = @constCast(id),
            .origin_workspace_root = workspace,
            .workspace_root = workspace,
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = .literal("en"),
            .history = if (std.mem.eql(u8, id, "older")) @constCast(&history) else &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
            .subagent_child = std.mem.eql(u8, id, "private-bit"),
            .recovery_checkpoint = if (private) checkpoint else null,
        });
        defer writable.deinit(alloc);
        try setTestMtime(writable.conversation_writer.file, 1_000);
    }
    const children = child_state.Store{ .sessions = &store, .parent_id = "older" };
    try children.markChildSession(alloc, "private-marker");
    var cache_writer = (try catalog_cache.Writer.init(store)).?;
    defer cache_writer.deinit();
    var empty = try listActionableCatalog(store, alloc, null, null, &cache_writer);
    defer empty.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), empty.summaries.items.len);
    try std.testing.expectEqualStrings("older", empty.summaries.items[0].id);
    {
        var writable = try store.resumeForWrite(alloc, "recovery");
        defer writable.deinit(alloc);
        _ = try writable.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 2);
        try std.testing.expectEqual(@as(u64, 0), try writable.conversation_writer.file.length(std.testing.io));
        var file = try writable.log.dir.dir.openFile(std.testing.io, "recovery.json", .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try setTestMtime(file, 2_000);
    }
    // Both the refresh and the cache hit must retain the zero-turn session.
    for (0..2) |_| {
        var catalog = try listActionableCatalog(store, alloc, null, null, &cache_writer);
        defer catalog.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), catalog.summaries.items.len);
        const first = catalog.summaries.items[0];
        try std.testing.expectEqualStrings("recovery", first.id);
        try std.testing.expectEqual(@as(usize, 0), first.history_len);
        try std.testing.expect(first.has_checkpoint);
        try std.testing.expectEqual(@as(i64, 2_000), first.updated_at_ms);
        try std.testing.expectEqualStrings(checkpoint.user.text, first.title.?);
        try std.testing.expectEqualStrings(checkpoint.user.text, first.preview.?);
    }
    {
        var resumed = try store.resumeTargetForWrite(alloc, .last, workspace, .{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqualStrings("recovery", resumed.active_id);
        try std.testing.expectEqual(@as(usize, 0), resumed.state.history.len);
        try std.testing.expectEqualStrings(checkpoint.user.text, resumed.state.recovery_checkpoint.?.user.text);
    }
    var dir = io_mod.VerifiedDir{ .dir = try store.canonical_root.sessions.?.dir.openDir(std.testing.io, "recovery", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var changed = checkpoint;
    changed.user.text = @constCast("Updated first request\nKeep all completed tool results");
    const bytes = try session_codec.encodeRecoveryCheckpoint(alloc, changed);
    defer alloc.free(bytes);
    const bound = try std.fmt.allocPrint(alloc, "{{\"conversation_seq\":0,\"checkpoint\":{s}}}\n", .{bytes});
    defer alloc.free(bound);
    {
        // In-place writes do not change the directory; the sidecar itself must
        // be part of the cache fingerprint, not just directory freshness.
        var file = try dir.dir.openFile(std.testing.io, "recovery.json", .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, bound, 0);
        try file.setLength(std.testing.io, bound.len);
        try setTestMtime(file, 3_000);
    }
    var updated = try listActionableCatalog(store, alloc, null, null, &cache_writer);
    defer updated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), updated.summaries.items.len);
    try std.testing.expectEqualStrings("Updated first request", updated.summaries.items[0].title.?);
    try std.testing.expectEqualStrings(changed.user.text, updated.summaries.items[0].preview.?);
    try std.testing.expectEqual(@as(i64, 3_000), updated.summaries.items[0].updated_at_ms);
    try io_mod.durableReplaceVerified(alloc, &dir, "recovery.json", "invalid checkpoint");
    var invalid = try listActionableCatalog(store, alloc, null, null, &cache_writer);
    defer invalid.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), invalid.summaries.items.len);
    try std.testing.expectEqualStrings("older", invalid.summaries.items[0].id);
    try io_mod.durableReplaceVerified(alloc, &dir, "recovery.json", bound);
    var restored = try listActionableCatalog(store, alloc, null, null, &cache_writer);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), restored.summaries.items.len);
    try dir.dir.deleteFile(std.testing.io, "recovery.json");
    var removed = try listActionableCatalog(store, alloc, null, null, &cache_writer);
    defer removed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), removed.summaries.items.len);
    try std.testing.expectEqualStrings("older", removed.summaries.items[0].id);
}

fn setTestMtime(file: std.Io.File, mtime_ms: i64) !void {
    const stamp = std.Io.Timestamp.fromNanoseconds(@as(i96, mtime_ms) * std.time.ns_per_ms);
    try file.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = stamp }, .modify_timestamp = .{ .new = stamp } });
}

test "managed child sessions are hidden from external read and resume" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    // `marked` is hidden only once its owner marker is written; `partial` has
    // the durable child bit but no owner sidecar.
    for ([_]struct { id: []const u8, durable_child: bool }{
        .{ .id = "marked", .durable_child = false },
        .{ .id = "partial", .durable_child = true },
    }) |case| {
        var durable = session_codec.DurableSessionState{
            .id = try alloc.dupe(u8, case.id),
            .origin_workspace_root = try alloc.dupe(u8, workspace),
            .workspace_root = try alloc.dupe(u8, workspace),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = session.ConversationLanguage.literal("en"),
            .history = try alloc.alloc(session.HistoryTurn, 0),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{
                .model = try alloc.dupe(u8, "test"),
                .effort = .auto,
                .fast_mode = false,
            },
            .last_subagent_work_id = if (case.durable_child) try alloc.dupe(u8, "work-1") else null,
            .subagent_child = case.durable_child,
        };
        defer durable.deinit(alloc);
        var writable = try store.startWritableSession(alloc, durable);
        writable.deinit(alloc);

        if (!case.durable_child) {
            var visible = try loadVisibleReadOnlyDetail(store, alloc, case.id, .{});
            visible.deinit(alloc);
            const state_store = child_state.Store{ .sessions = &store, .parent_id = "parent" };
            try state_store.markChildSession(alloc, case.id);
        }
        try std.testing.expectError(error.SessionNotFound, loadVisibleReadOnlyDetail(store, alloc, case.id, .{}));
        try std.testing.expectError(
            error.OneOffSessionNotResumable,
            resumeForExternalPrompt(store, alloc, .{ .id = case.id }, workspace, .{}),
        );
    }
}

test "session discovery reports access denied for an existing session detail" {
    if (comptime @import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX file permission denial is unavailable");
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initFromHome(alloc, home, home);
    defer store.deinit(alloc);
    var writer = try store.startWritableSession(alloc, .{
        .id = @constCast("denied"),
        .origin_workspace_root = home,
        .workspace_root = home,
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer writer.deinit(alloc);
    const dir = writer.log.dir.dir;
    try dir.setFilePermissions(std.testing.io, "events.jsonl", .fromMode(0), .{});
    defer dir.setFilePermissions(std.testing.io, "events.jsonl", io_mod.private_file_permissions, .{}) catch {};

    try std.testing.expectError(error.SessionNotFound, loadVisibleReadOnlyDetail(store, alloc, "missing", .{}));
    var listed = try store.readOnlyCandidate(alloc, "denied", null);
    defer listed.deinit(alloc);
    try std.testing.expectEqualStrings("denied", listed.summary.id);
    if (loadVisibleReadOnlyDetail(store, alloc, "denied", .{})) |value| {
        var detail = value;
        detail.deinit(alloc);
        return test_tier.skip(.platform_unsupported, "the current user bypasses file permission denial");
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);
}
