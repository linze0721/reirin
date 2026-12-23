const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const credentials = @import("../../auth/credentials.zig");
const configured_provider = @import("../../config/configured_provider.zig");
const secret = @import("../../auth/secret.zig");
const collections = @import("../../shared/collections.zig");
const model_catalog = @import("../../providers/model_catalog.zig");
const model_catalog_metadata = @import("../../providers/model_catalog_metadata.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const io_mod = @import("../../shared/io.zig");
const ui_wake = @import("../../shared/ui_wake.zig");
const menu_models = @import("../../output/menu_models.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");

const Allocator = std.mem.Allocator;

const ModelCacheState = enum {
    idle,
    loading,
    ready,
    failed,
};

const CatalogOutcome = struct {
    loaded: ?model_catalog.Provenance = null,
    last_failure: ?model_catalog.FailedOutcome = null,
};

const OwnedCatalogAccess = struct {
    access: credentials.CatalogAccess,

    fn init(alloc: Allocator, access: credentials.CatalogAccess) !OwnedCatalogAccess {
        return switch (access) {
            .public_only, .host_managed => .{ .access = access },
            .authenticated => |authenticated| blk: {
                const credential = try mem_utils.dupe(alloc, authenticated.credential);
                errdefer secret.zeroAndFree(alloc, credential);

                const account_id = if (access.accountId()) |account|
                    try mem_utils.dupe(alloc, account)
                else
                    null;
                errdefer if (account_id) |account| mem_utils.free(alloc, account);

                break :blk .{
                    .access = .{
                        .authenticated = .{
                            .source = authenticated.source,
                            .credential = credential,
                            .account_id = account_id,
                        },
                    },
                };
            },
        };
    }

    fn deinit(self: *OwnedCatalogAccess, alloc: Allocator) void {
        switch (self.access) {
            .public_only, .host_managed => {},
            .authenticated => |access| {
                secret.zeroAndFree(alloc, @constCast(access.credential));
                if (access.account_id) |account| mem_utils.free(alloc, @constCast(account));
            },
        }
        self.* = undefined;
    }
};

/// Another configured provider listed alongside the active one. `label` and
/// `definition` borrow the configured registry, and `provider.context` points
/// into it; the registry outlives this runtime (provider_runtime retires old
/// registries until teardown).
pub const PeerSource = struct {
    label: []const u8,
    provider: model_catalog.Provider,
    definition: *const configured_provider.Definition,
};

const PeerSlot = struct {
    source: PeerSource,
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    state: menu_models.ProviderTab.State = .loading,
    needs_fetch: bool = true,
};

/// Peer catalogs are refetched at most this often while the provider set is unchanged.
const peer_refresh_ms: i64 = 5 * std.time.ms_per_min;
/// Upper bound on concurrent peer catalog HTTP fetches.
const max_peer_workers: usize = 6;

pub const Runtime = struct {
    const Self = @This();

    alloc: Allocator,
    models_path: []const u8,
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    state: ModelCacheState = .idle,
    completion_pending: bool = false,
    last_attempt_ms: i64 = 0,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    requested_access: ?model_catalog.AccessMetadata = null,
    outcome: CatalogOutcome = .{},
    menu: menu_models.ModelMenu = .{},
    /// Configured id of the provider that owns `catalog`; borrowed like PeerSource.label.
    active_label: []const u8 = "",
    /// Guarded by `mutex` for catalog/state; the slot list itself changes only
    /// while no peer thread runs.
    peers: std.ArrayList(PeerSlot) = .empty,
    peer_thread: ?std.Thread = null,
    peer_running: std.atomic.Value(bool) = .init(false),
    peer_cancel: std.atomic.Value(bool) = .init(false),
    peer_next_index: std.atomic.Value(usize) = .init(0),
    peer_started_ms: i64 = 0,
    provider_invalidated: bool = false,

    pub fn init(alloc: Allocator, models_path: []const u8) Self {
        return .{
            .alloc = alloc,
            .models_path = models_path,
        };
    }

    pub fn deinit(self: *Self) void {
        self.cancelAndJoin();
        self.clearPeers();
        self.peers.deinit(self.alloc);
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
    }

    /// Loads every other configured provider's catalog with bounded parallelism,
    /// seeding cached catalogs synchronously first so warm peers need no network
    /// wait. A no-op while the same provider set is loading or was loaded within
    /// `peer_refresh_ms`.
    pub fn startPeerWarmup(self: *Self, active_label: []const u8, sources: []const PeerSource) !void {
        return self.startPeerWarmupAt(active_label, sources, io_mod.milliTimestamp());
    }

    fn startPeerWarmupAt(self: *Self, active_label: []const u8, sources: []const PeerSource, now: i64) !void {
        if (self.providerInvalidated()) return;
        if (self.samePeers(active_label, sources) and
            (self.peer_running.load(.seq_cst) or now - self.peer_started_ms < peer_refresh_ms)) return;

        self.clearPeers();
        try self.peers.ensureTotalCapacity(self.alloc, sources.len);
        self.mutex.lockUncancelable(io_mod.getIo());
        self.active_label = active_label;
        for (sources) |source| self.peers.appendAssumeCapacity(.{ .source = source });
        self.completion_pending = true;
        self.mutex.unlock(io_mod.getIo());
        self.peer_started_ms = now;
        if (sources.len == 0) return;

        var pending_count: usize = 0;
        var has_cached_lookup = false;
        for (self.peers.items) |slot| if (slot.source.provider.lookup_cached_fn != null) {
            has_cached_lookup = true;
            break;
        };
        var key_snapshot: ?@import("../../auth/provider_keys.zig").Snapshot = if (has_cached_lookup)
            @import("../../auth/provider_keys.zig").Snapshot.loadAll(self.alloc) catch null
        else
            null;
        defer if (key_snapshot) |*snap| snap.deinit(self.alloc);
        const snap_ptr: ?*const @import("../../auth/provider_keys.zig").Snapshot = if (key_snapshot) |*snap| snap else null;
        for (self.peers.items) |*slot| {
            if (self.hydratePeerFromCache(slot, snap_ptr)) {
                if (slot.needs_fetch) pending_count += 1;
            } else {
                pending_count += 1;
            }
        }
        if (pending_count == 0) {
            ui_wake.notify();
            return;
        }

        self.peer_cancel.store(false, .seq_cst);
        self.peer_next_index.store(0, .seq_cst);
        self.peer_running.store(true, .seq_cst);
        errdefer {
            self.peer_running.store(false, .seq_cst);
            self.mutex.lockUncancelable(io_mod.getIo());
            for (self.peers.items) |*slot| if (slot.state == .loading) {
                slot.state = .ready;
            };
            self.completion_pending = true;
            self.mutex.unlock(io_mod.getIo());
            ui_wake.notify();
        }
        self.peer_thread = try io_mod.spawnThread(.{}, peerThreadMain, .{self});
    }

    /// Synchronously seeds a peer slot from the shared disk/memory cache without
    /// any network I/O. Returns true when the slot's cache state was resolved
    /// (fresh or stale) and `slot.needs_fetch` reflects whether a refresh is due.
    fn hydratePeerFromCache(self: *Self, slot: *PeerSlot, key_snapshot: ?*const @import("../../auth/provider_keys.zig").Snapshot) bool {
        if (slot.source.provider.lookup_cached_fn == null) return false;
        const definition = slot.source.definition.*;
        const token_opt: ?[]const u8 = if (definition.auth == .none)
            ""
        else if (key_snapshot) |snap|
            snap.get(definition.id)
        else
            return false;
        const access: credentials.CatalogAccess = if (token_opt) |token|
            credentials.catalogAccessForCredential(.configured, token)
        else
            .{ .public_only = .no_credential };
        const cached = (slot.source.provider.lookupCached(self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .view = .picker,
        }) catch return false) orelse return false;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        model_catalog.freeModelCatalog(self.alloc, &slot.catalog);
        slot.catalog = cached.catalog;
        slot.state = if (token_opt == null) .no_key else .ready;
        slot.needs_fetch = !cached.fresh;
        self.completion_pending = true;
        return true;
    }

    fn samePeers(self: *Self, active_label: []const u8, sources: []const PeerSource) bool {
        if (!std.mem.eql(u8, self.active_label, active_label) or self.peers.items.len != sources.len) return false;
        for (self.peers.items, sources) |slot, source| {
            if (slot.source.definition != source.definition) return false;
        }
        return true;
    }

    /// Stops and joins the peer loader, then frees every peer catalog.
    fn clearPeers(self: *Self) void {
        self.peer_cancel.store(true, .seq_cst);
        if (self.peer_thread) |thread| {
            self.peer_thread = null;
            thread.join();
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.peers.items) |*slot| model_catalog.freeModelCatalog(self.alloc, &slot.catalog);
        self.peers.clearRetainingCapacity();
    }

    fn peerThreadMain(self: *Self) void {
        defer {
            self.peer_running.store(false, .seq_cst);
            ui_wake.notify();
        }
        var pending: usize = 0;
        for (self.peers.items) |slot| if (slot.needs_fetch) {
            pending += 1;
        };
        const worker_count = @min(pending, max_peer_workers);
        var helpers: [max_peer_workers - 1]?std.Thread = @splat(null);
        if (worker_count > 1) {
            for (helpers[0 .. worker_count - 1]) |*slot| {
                slot.* = io_mod.spawnThread(.{}, peerWorkerLoop, .{self}) catch null;
            }
        }
        peerWorkerLoop(self);
        for (helpers) |maybe_thread| {
            if (maybe_thread) |thread| thread.join();
        }
    }

    fn peerWorkerLoop(self: *Self) void {
        while (!self.peer_cancel.load(.seq_cst)) {
            const index = self.peer_next_index.fetchAdd(1, .seq_cst);
            if (index >= self.peers.items.len) return;
            if (!self.peers.items[index].needs_fetch) continue;
            self.loadPeer(index) catch |err| {
                telemetry.event(.err, "model_catalog", "load", .{}, "outcome=peer_failed provider={s} reason={s}", .{ self.peers.items[index].source.label, @errorName(err) });
                self.mutex.lockUncancelable(io_mod.getIo());
                self.peers.items[index].state = .ready;
                self.completion_pending = true;
                self.mutex.unlock(io_mod.getIo());
            };
            ui_wake.notify();
        }
    }

    fn loadPeer(self: *Self, index: usize) !void {
        const source = self.peers.items[index].source;
        // Each provider's key goes only to that provider's endpoint.
        var credential = try credentials.loadDefinitionCredential(self.alloc, source.definition.*);
        defer if (credential) |*owned| owned.deinit(self.alloc);
        const access: credentials.CatalogAccess = if (credential) |owned|
            credentials.catalogAccessForCredential(owned.source, owned.token)
        else
            .{ .public_only = .no_credential };
        // Endpoint failures already degrade to the provider's model_metadata.
        var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = switch (model_catalog.fetchWithPublicFallback(source.provider, self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = &self.peer_cancel,
            .view = .picker,
        })) {
            .loaded => |loaded| loaded.catalog,
            .failed => |failure| return failure.failure.asError(),
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        const slot = &self.peers.items[index];
        if (catalog.items.len == 0 and slot.catalog.items.len > 0) {
            model_catalog.freeModelCatalog(self.alloc, &catalog);
        } else {
            model_catalog.freeModelCatalog(self.alloc, &slot.catalog);
            slot.catalog = catalog;
        }
        slot.state = if (credential == null) .no_key else .ready;
        self.completion_pending = true;
        self.mutex.unlock(io_mod.getIo());
    }

    pub fn startWarmup(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) !void {
        return self.startWarmupAt(provider, access, io_mod.milliTimestamp());
    }

    fn startWarmupAt(self: *Self, provider: model_catalog.Provider, access: credentials.CatalogAccess, now: i64) !void {
        if (!self.beginLoad(access, provider.refresh_interval_ms, now)) return;
        errdefer |err| self.markFailed(.{
            .access = .init(access),
            .anonymous_fallback_used = false,
            .failure = .{
                .category = if (err == error.OutOfMemory) .resource_exhausted else .runtime,
                .retryable = err != error.OutOfMemory,
            },
        });

        if (try provider.lookupCached(self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .view = .picker,
        })) |cached| {
            const provenance: model_catalog.Provenance = .{ .access = model_catalog.AccessMetadata.init(access) };
            self.mutex.lockUncancelable(io_mod.getIo());
            model_catalog.freeModelCatalog(self.alloc, &self.catalog);
            self.catalog = cached.catalog;
            self.outcome = .{ .loaded = provenance };
            self.completion_pending = true;
            if (cached.fresh) {
                self.state = .ready;
                const entries = self.catalog.items.len;
                self.mutex.unlock(io_mod.getIo());
                recordLoadReady(entries, false, provenance);
                ui_wake.notify();
                return;
            }
            self.mutex.unlock(io_mod.getIo());
            ui_wake.notify();
        }

        var owned_access = try OwnedCatalogAccess.init(self.alloc, access);
        errdefer owned_access.deinit(self.alloc);
        self.thread = try io_mod.spawnThread(.{}, preloadThreadMain, .{ self, provider, owned_access });
    }

    /// Loads the catalog inline for cooperative single-threaded hosts.
    pub fn loadCooperative(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) void {
        if (!self.beginLoad(access, provider.refresh_interval_ms, io_mod.milliTimestamp())) return;

        const result = model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        });
        var loaded = switch (result) {
            .loaded => |loaded| loaded,
            .failed => |failure| {
                self.markFailed(failure);
                return;
            },
        };

        self.mutex.lockUncancelable(io_mod.getIo());
        if (loaded.catalog.items.len == 0 and self.outcome.loaded != null and self.catalog.items.len > 0) {
            model_catalog.freeModelCatalog(self.alloc, &loaded.catalog);
            self.outcome.last_failure = if (loaded.provenance.fallback_failure) |failure|
                .{
                    .access = loaded.provenance.access,
                    .anonymous_fallback_used = loaded.provenance.anonymous_fallback_used,
                    .failure = failure,
                }
            else
                null;
            self.state = .ready;
            self.completion_pending = true;
            const retained_entries = self.catalog.items.len;
            self.mutex.unlock(io_mod.getIo());
            recordLoadReady(retained_entries, true, loaded.provenance);
            return;
        }
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = loaded.catalog;
        self.outcome = .{ .loaded = loaded.provenance };
        self.state = .ready;
        self.completion_pending = true;
        const loaded_entries = self.catalog.items.len;
        self.mutex.unlock(io_mod.getIo());
        recordLoadReady(loaded_entries, false, loaded.provenance);
    }

    fn beginLoad(self: *Self, access: credentials.CatalogAccess, refresh_interval_ms: ?i64, now: i64) bool {
        self.finishThreadIfDone();

        const requested_access = model_catalog.AccessMetadata.init(access);
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.provider_invalidated) {
            self.mutex.unlock(io_mod.getIo());
            return false;
        }
        const access_changed = self.state != .idle and
            (self.requested_access == null or
                !std.meta.eql(self.requested_access.?, requested_access));
        var reused_public_catalog = false;
        if (access_changed and
            self.state == .ready and
            requested_access.level == .public_only)
        {
            if (self.outcome.loaded) |*loaded| {
                if (loaded.access.level == .public_only) {
                    self.requested_access = requested_access;
                    loaded.* = .{ .access = requested_access };
                    self.outcome.last_failure = null;
                    if (self.menu.active) {
                        self.menu.catalog_state = modelMenuCatalogState(self.outcome);
                    }
                    reused_public_catalog = true;
                }
            }
        }
        self.mutex.unlock(io_mod.getIo());
        if (reused_public_catalog) return false;
        if (access_changed) self.reset();

        self.mutex.lockUncancelable(io_mod.getIo());
        const expired = if (refresh_interval_ms) |interval|
            now < self.last_attempt_ms or now - self.last_attempt_ms >= interval
        else
            false;
        const should_load = switch (self.state) {
            .idle => true,
            .failed => now - self.last_attempt_ms >= 1000,
            .ready => if (self.outcome.last_failure) |failed|
                expired or (failed.failure.retryable and now - self.last_attempt_ms >= 1000)
            else
                expired,
            .loading => false,
        };
        if (!should_load) {
            self.mutex.unlock(io_mod.getIo());
            return false;
        }
        self.state = .loading;
        self.last_attempt_ms = now;
        self.requested_access = requested_access;
        self.mutex.unlock(io_mod.getIo());
        self.cancel_requested.store(false, .seq_cst);
        return true;
    }

    pub fn reset(self: *Self) void {
        self.cancelAndJoin();

        self.mutex.lockUncancelable(io_mod.getIo());
        self.menu.deinit(self.alloc);
        const preserve_public = if (self.outcome.loaded) |loaded|
            loaded.access.level == .public_only
        else
            false;
        if (!preserve_public) {
            model_catalog.freeModelCatalog(self.alloc, &self.catalog);
            self.catalog = .empty;
            self.outcome = .{};
        }
        self.state = .idle;
        self.completion_pending = false;
        self.last_attempt_ms = 0;
        self.requested_access = null;
        self.mutex.unlock(io_mod.getIo());
        self.cancel_requested.store(false, .seq_cst);
    }

    /// A model preference commit cannot wait for provider I/O. Hide old-route
    /// metadata immediately and let the ordinary poll collect finished loaders.
    pub fn invalidateProvider(self: *Self) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.provider_invalidated = true;
        self.cancel_requested.store(true, .seq_cst);
        self.peer_cancel.store(true, .seq_cst);
        self.menu.clearSnapshot(self.alloc);
        self.menu.load_state = .loading;
    }

    pub fn providerInvalidated(self: *Self) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.provider_invalidated;
    }

    pub fn resetForProviderChange(self: *Self) void {
        telemetry.event(.info, "model_catalog", "reset", .{}, "model catalog reset reason=provider_changed", .{});
        self.reset();
        // The old active provider becomes a peer and vice versa.
        self.clearPeers();
        self.peer_started_ms = 0;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = .empty;
        self.outcome = .{};
        self.provider_invalidated = false;
    }

    /// Installs a catalog that was completely fetched and validated before the
    /// caller's publication boundary. Ownership transfers without allocation.
    fn adoptOwnedCatalog(
        self: *Self,
        access: credentials.CatalogAccess,
        provider: []const u8,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
    ) void {
        self.cancelAndJoin();

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.active_label = provider;
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        self.outcome = .{ .loaded = .{
            .access = model_catalog.AccessMetadata.init(access),
        } };
        self.state = .ready;
        self.completion_pending = true;
        self.last_attempt_ms = io_mod.milliTimestamp();
        self.requested_access = model_catalog.AccessMetadata.init(access);
        self.cancel_requested.store(false, .seq_cst);
        const entries = self.catalog.items.len;
        telemetry.event(.info, "model_catalog", "load", .{}, "outcome=adopted entries={d}", .{entries});
    }

    pub fn isLoading(self: *Self) bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.provider_invalidated or self.state == .loading;
    }

    pub fn openMenu(self: *Self) !void {
        return self.openMenuWith(null);
    }

    /// Opens the same catalog with a leading Default row for a model setting.
    pub fn openDefaultModelMenu(self: *Self, setting: menu_models.DefaultModelSetting) !void {
        return self.openMenuWith(setting);
    }

    fn openMenuWith(self: *Self, default_row: ?menu_models.DefaultModelSetting) !void {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());

        var next: menu_models.ModelMenu = .{ .active = true, .default_row = default_row };
        errdefer next.deinit(self.alloc);
        try self.refreshMenuLocked(&next);
        self.menu.deinit(self.alloc);
        self.menu = next;
    }

    pub fn closeMenu(self: *Self) void {
        self.menu.deinit(self.alloc);
    }

    pub fn setMenuQuery(self: *Self, query: []const u8) void {
        self.menu.setQuery(query);
    }

    pub fn pollLoadTransition(self: *Self) !bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        const invalidated = self.provider_invalidated;
        const loaders_done = self.state != .loading and !self.peer_running.load(.acquire);
        self.mutex.unlock(io_mod.getIo());
        if (invalidated) {
            if (!loaders_done) return false;
            self.resetForProviderChange();
            return true;
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.completion_pending) return false;

        if (self.menu.active) try self.refreshMenuLocked(&self.menu);
        self.completion_pending = false;
        return true;
    }

    pub fn isFailed(self: *Self) bool {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.state == .failed;
    }

    pub fn snapshotCachedModelIds(self: *Self, alloc: Allocator) !?std.ArrayList([]u8) {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.provider_invalidated or self.state != .ready or self.catalog.items.len == 0) return null;

        return try model_catalog.projectModelIds(alloc, self.catalog.items);
    }

    pub const Snapshot = struct {
        catalog: std.ArrayList(model_catalog.ModelCatalogEntry),
        /// Parallel to catalog. Peer labels borrow the snapshot's qualified ids.
        sources: []const []const u8,
        active_provider: ?[]u8,
        private_models_hidden: bool,
        public_only_reason: ?credentials.CatalogPublicOnlyReason,
        access_level: ?model_catalog.AccessLevel = null,
        credential_source: ?credentials.Source = null,
        loading: bool = false,

        pub fn deinit(self: *Snapshot, alloc: Allocator) void {
            alloc.free(self.sources);
            if (self.active_provider) |label| alloc.free(label);
            model_catalog.freeModelCatalog(alloc, &self.catalog);
            self.* = undefined;
        }
    };

    /// Owned catalog and actual configured-provider provenance, including
    /// peer-qualified ids. The caller releases both with Snapshot.deinit.
    pub fn snapshotCatalog(self: *Self, alloc: Allocator) !Snapshot {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const loading = self.provider_invalidated or self.state == .loading or self.peer_running.load(.acquire);
        if (self.provider_invalidated) return .{ .catalog = .empty, .sources = &.{}, .active_provider = null, .private_models_hidden = false, .public_only_reason = null, .loading = true };
        var result: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(alloc, &result);
        var sources: std.ArrayList([]const u8) = .empty;
        errdefer sources.deinit(alloc);
        const active_provider = if (self.catalog.items.len != 0) try alloc.dupe(u8, self.active_label) else null;
        errdefer if (active_provider) |label| alloc.free(label);
        for (self.catalog.items) |entry| {
            try appendSnapshotEntry(alloc, &result, entry, null);
            try sources.append(alloc, active_provider.?);
        }
        const visibility = modelMenuCatalogState(self.outcome);
        var private_models_hidden = visibility.private_models_hidden;
        var public_only_reason = visibility.public_only_reason;
        for (self.peers.items) |peer| if (peer.state == .no_key) {
            private_models_hidden = true;
            if (public_only_reason == null) public_only_reason = .no_credential;
        };
        for (self.peers.items) |peer| for (peer.catalog.items) |entry| {
            try appendSnapshotEntry(alloc, &result, entry, peer.source.label);
            const qualified = result.items[result.items.len - 1].id;
            try sources.append(alloc, qualified[0..peer.source.label.len]);
        };
        return .{ .catalog = result, .sources = try sources.toOwnedSlice(alloc), .active_provider = active_provider, .private_models_hidden = private_models_hidden, .public_only_reason = public_only_reason, .access_level = visibility.access_level, .credential_source = visibility.source, .loading = loading };
    }

    fn appendSnapshotEntry(alloc: Allocator, result: *std.ArrayList(model_catalog.ModelCatalogEntry), entry: model_catalog.ModelCatalogEntry, provider: ?[]const u8) !void {
        var copy = entry;
        copy.id = if (provider) |label| try std.fmt.allocPrint(alloc, "{s}/{s}", .{ label, entry.id }) else try alloc.dupe(u8, entry.id);
        errdefer alloc.free(copy.id);
        copy.model_type = try alloc.dupe(u8, entry.model_type);
        errdefer alloc.free(copy.model_type);
        copy.reasoning_efforts = .empty;
        errdefer copy.reasoning_efforts.deinit(alloc);
        try copy.reasoning_efforts.appendSlice(alloc, entry.reasoning_efforts.items);
        copy.web_search_price = if (entry.web_search_price) |price| try alloc.dupe(u8, price) else null;
        errdefer if (copy.web_search_price) |price| alloc.free(price);
        try result.append(alloc, copy);
    }

    /// Keeps the already fetched picker catalog instead of listing twice after
    /// a successful route commit. The capability resolver owns the original.
    pub fn adoptSnapshot(self: *Self, access: credentials.CatalogAccess, provider: []const u8, entries: []const model_catalog.ModelCatalogEntry) !void {
        var owned: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(self.alloc, &owned);
        for (entries) |entry| try appendSnapshotEntry(self.alloc, &owned, entry, null);
        self.adoptOwnedCatalog(access, provider, &owned);
    }

    pub fn metadataForModel(self: *Self, model: []const u8) ?model_capabilities.GatewayMetadata {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.provider_invalidated or self.state != .ready) return null;

        const entry = findCatalogModel(self.catalog.items, model) orelse return null;
        return model_catalog_metadata.fromCatalogEntry(entry.*);
    }

    const TraceSnapshot = struct {
        state: []const u8,
        entries: usize,
        last_attempt_ms: i64,
        failure_category: ?[]const u8,
        failure_http_status: ?std.http.Status,
        failure_retryable: bool,
        anonymous_fallback: bool,
    };

    /// Point-in-time catalog state for the /trace report; the returned struct
    /// owns no memory and stays valid after the lock is released.
    pub fn snapshotForTrace(self: *Self) TraceSnapshot {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const failure = self.outcome.last_failure;
        return .{
            .state = @tagName(self.state),
            .entries = self.catalog.items.len,
            .last_attempt_ms = self.last_attempt_ms,
            .failure_category = if (failure) |failed| @tagName(failed.failure.category) else null,
            .failure_http_status = if (failure) |failed| failed.failure.http_status else null,
            .failure_retryable = if (failure) |failed| failed.failure.retryable else false,
            .anonymous_fallback = if (failure) |failed| failed.anonymous_fallback_used else false,
        };
    }

    pub fn resolveForRequest(
        self: *Self,
        model: []const u8,
        cancel_flag: *std.atomic.Value(bool),
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        return self.resolveForRequestWithWait(model, cancel_flag, RequestWait{});
    }

    const RequestWait = struct {
        fn wait(_: @This()) error{Cancelled}!void {
            io_mod.sleep(std.time.ns_per_ms) catch return error.Cancelled;
        }
    };

    fn resolveForRequestWithWait(
        self: *Self,
        model: []const u8,
        cancel_flag: *std.atomic.Value(bool),
        waiter: anytype,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        while (true) {
            self.finishThreadIfDone();
            self.mutex.lockUncancelable(io_mod.getIo());
            const state = if (self.provider_invalidated) ModelCacheState.idle else self.state;
            if (state == .ready) {
                const metadata = if (findCatalogModel(self.catalog.items, model)) |entry|
                    model_catalog_metadata.fromCatalogEntry(entry.*)
                else
                    null;
                self.mutex.unlock(io_mod.getIo());
                telemetry.event(
                    .debug,
                    "model_catalog",
                    "lookup",
                    .{},
                    "interactive model catalog lookup outcome={s} model={s}",
                    .{ if (metadata != null) "ready_hit" else "missing_entry", model },
                );
                if (metadata == null) {
                    telemetry.event(.warn, "model_catalog", "lookup", .{}, "outcome=missing_entry model={s}", .{model});
                }
                return model_capabilities.resolveCapabilities(model, metadata);
            }
            self.mutex.unlock(io_mod.getIo());

            switch (state) {
                .loading => {
                    if (cancel_flag.load(.seq_cst)) {
                        telemetry.event(
                            .debug,
                            "model_catalog",
                            "lookup",
                            .{},
                            "interactive model catalog lookup outcome=cancelled model={s}",
                            .{model},
                        );
                        telemetry.event(.debug, "model_catalog", "lookup", .{}, "outcome=cancelled model={s}", .{model});
                        return error.Cancelled;
                    }
                    try waiter.wait();
                },
                .failed, .idle => {
                    telemetry.event(
                        .debug,
                        "model_catalog",
                        "lookup",
                        .{},
                        "interactive model catalog lookup outcome={s} model={s}",
                        .{ if (state == .failed) "cache_failed" else "cache_unavailable", model },
                    );
                    telemetry.event(.warn, "model_catalog", "lookup", .{}, "outcome={s} model={s}", .{
                        if (state == .failed) "cache_failed" else "cache_unavailable",
                        model,
                    });
                    return model_capabilities.capabilitiesForModel(model);
                },
                .ready => unreachable,
            }
        }
    }

    pub fn catalogModelCompletion(self: *Self, model: []const u8) ?[]const u8 {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.provider_invalidated or self.state != .ready) return null;

        const entry = findCatalogModel(self.catalog.items, model) orelse return null;
        return entry.id;
    }

    pub fn modelCompletions(self: *Self, query: []const u8, out: [][]const u8) usize {
        self.finishThreadIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.provider_invalidated or self.state != .ready) return 0;

        var count: usize = 0;
        for (self.catalog.items) |entry| {
            if (count >= out.len) break;
            if (query.len == 0 or text_utils.containsIgnoreCase(entry.id, query)) {
                out[count] = entry.id;
                count += 1;
            }
        }
        return count;
    }

    fn preloadThreadMain(
        self: *Self,
        provider: model_catalog.Provider,
        owned_access: OwnedCatalogAccess,
    ) void {
        defer ui_wake.notify();
        var access = owned_access;
        defer access.deinit(self.alloc);

        const result = model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = access.access,
            .endpoint = self.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        });
        var loaded = switch (result) {
            .loaded => |loaded| loaded,
            .failed => |failure| {
                self.markFailed(failure);
                return;
            },
        };

        self.mutex.lockUncancelable(io_mod.getIo());
        if (loaded.catalog.items.len == 0 and self.outcome.loaded != null and self.catalog.items.len > 0) {
            model_catalog.freeModelCatalog(self.alloc, &loaded.catalog);
            self.outcome.last_failure = if (loaded.provenance.fallback_failure) |failure|
                .{
                    .access = loaded.provenance.access,
                    .anonymous_fallback_used = loaded.provenance.anonymous_fallback_used,
                    .failure = failure,
                }
            else
                null;
            self.state = .ready;
            const retained_entries = self.catalog.items.len;
            self.mutex.unlock(io_mod.getIo());
            recordLoadReady(retained_entries, true, loaded.provenance);
            return;
        }
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = loaded.catalog;
        self.outcome = .{ .loaded = loaded.provenance };
        self.state = .ready;
        const loaded_entries = self.catalog.items.len;
        self.mutex.unlock(io_mod.getIo());
        recordLoadReady(loaded_entries, false, loaded.provenance);
    }

    fn recordLoadReady(entries: usize, reused_previous: bool, provenance: model_catalog.Provenance) void {
        telemetry.event(if (reused_previous or provenance.fallback_failure != null) .warn else .info, "model_catalog", "load", .{}, "outcome=ready entries={d} reused_previous={s} anonymous_fallback={s} fallback_failure={s}", .{
            entries,
            boolLabel(reused_previous),
            boolLabel(provenance.anonymous_fallback_used),
            boolLabel(provenance.fallback_failure != null),
        });
    }

    fn markFailed(self: *Self, failure: model_catalog.FailedOutcome) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.outcome.last_failure = failure;
        self.state = if (self.outcome.loaded != null and self.catalog.items.len > 0) .ready else .failed;
        self.completion_pending = true;
        const kept_previous = self.state == .ready;
        self.mutex.unlock(io_mod.getIo());
        telemetry.event(if (failure.failure.category == .cancellation) .debug else .err, "model_catalog", "load", .{}, "outcome=failed category={s} status={d} retryable={s} anonymous_fallback={s} kept_previous_catalog={s}", .{
            @tagName(failure.failure.category),
            if (failure.failure.http_status) |status| @intFromEnum(status) else 0,
            boolLabel(failure.failure.retryable),
            boolLabel(failure.anonymous_fallback_used),
            boolLabel(kept_previous),
        });
    }

    fn cancelAndJoin(self: *Self) void {
        self.cancel_requested.store(true, .seq_cst);
        if (self.thread) |thread| {
            self.thread = null;
            thread.join();
        }
    }

    fn finishThreadIfDone(self: *Self) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const should_join = self.state != .loading and self.thread != null;
        const thread = if (should_join) self.thread.? else null;
        if (should_join) self.thread = null;
        self.mutex.unlock(io_mod.getIo());
        if (thread) |handle| {
            handle.join();
            self.mutex.lockUncancelable(io_mod.getIo());
            self.completion_pending = true;
            self.mutex.unlock(io_mod.getIo());
        }
    }

    fn refreshMenuLocked(self: *Self, menu: *menu_models.ModelMenu) !void {
        if (self.provider_invalidated) {
            menu.clearSnapshot(self.alloc);
            menu.load_state = .loading;
            return;
        }
        const peers_ready = self.peers.items.len > 0;
        switch (self.state) {
            .idle, .loading => if (!peers_ready) {
                menu.clearSnapshot(self.alloc);
                menu.load_state = .loading;
            } else try self.hydrateLocked(menu, &.{}),
            .failed => if (!peers_ready) {
                menu.clearSnapshot(self.alloc);
                menu.load_state = .failed;
            } else try self.hydrateLocked(menu, &.{}),
            .ready => try self.hydrateLocked(menu, self.catalog.items),
        }
        menu.catalog_state = modelMenuCatalogState(self.outcome);
    }

    /// Active provider rows first, then each peer in registry order. The
    /// selected tab survives a refresh while its provider is still listed.
    fn hydrateLocked(
        self: *Self,
        menu: *menu_models.ModelMenu,
        active_catalog: []const model_catalog.ModelCatalogEntry,
    ) !void {
        const active_label = if (self.peers.items.len > 0) self.active_label else null;
        var groups: [configured_provider.max_providers + 1]CatalogGroup = undefined;
        groups[0] = .{
            .label = active_label,
            .catalog = active_catalog,
            .state = switch (self.state) {
                .ready => .ready,
                .idle, .loading => .loading,
                .failed => .ready,
            },
            .active = true,
        };
        const peer_count = self.peers.items.len;
        for (self.peers.items[0..peer_count], 1..) |slot, index| groups[index] = .{
            .label = slot.source.label,
            .catalog = slot.catalog.items,
            .state = slot.state,
            .active = false,
        };
        const previous_filter = menu.providerFilter();
        var previous_buf: [configured_provider.max_id_bytes]u8 = undefined;
        const previous = if (previous_filter) |label| blk: {
            @memcpy(previous_buf[0..label.len], label);
            break :blk previous_buf[0..label.len];
        } else null;
        // Background loads must not move the cursor the user is browsing with.
        const selected_index = menu.selected_index;
        const window_start = menu.window_start;
        try hydrateMenuSnapshot(self.alloc, menu, groups[0 .. peer_count + 1]);
        if (previous) |label| for (menu.tabs.items, 1..) |tab, index| {
            if (std.mem.eql(u8, tab.label, label)) menu.provider_index = index;
        };
        if (previous == null or menu.provider_index != 0) {
            const count = menu.filteredItemCount();
            menu.selected_index = if (count == 0) 0 else @min(selected_index, count - 1);
            menu.window_start = @min(window_start, menu.selected_index);
        }
    }
};

/// One provider's rows. `label` null means an unlabeled single-provider menu.
const CatalogGroup = struct {
    label: ?[]const u8,
    catalog: []const model_catalog.ModelCatalogEntry,
    state: menu_models.ProviderTab.State,
    active: bool,
};

fn boolLabel(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn modelMenuCatalogState(outcome: CatalogOutcome) menu_models.ModelMenuCatalogState {
    const access = if (outcome.last_failure) |failed|
        if (outcome.loaded == null or failed.anonymous_fallback_used)
            failed.access
        else
            outcome.loaded.?.access
    else if (outcome.loaded) |loaded|
        loaded.access
    else
        return .{};
    const failure = if (outcome.last_failure) |failed|
        failed.failure
    else if (outcome.loaded) |loaded|
        loaded.fallback_failure
    else
        null;
    return .{
        .access_level = access.level,
        .source = access.source,
        .public_only_reason = access.public_only_reason,
        .private_models_hidden = access.private_models_may_be_hidden,
        .failure = if (failure) |failed| .{
            .category = failed.category,
            .retryable = failed.retryable,
        } else null,
    };
}

fn hydrateMenuSnapshot(
    alloc: Allocator,
    menu: *menu_models.ModelMenu,
    groups: []const CatalogGroup,
) !void {
    var items: std.ArrayList(menu_models.ModelMenuItem) = .empty;
    errdefer {
        for (items.items) |item| item.deinit(alloc);
        items.deinit(alloc);
    }
    var tabs: std.ArrayList(menu_models.ProviderTab) = .empty;
    errdefer tabs.deinit(alloc);
    var total: usize = 0;
    for (groups) |group| total += group.catalog.len;
    try items.ensureTotalCapacity(alloc, total);
    try tabs.ensureTotalCapacity(alloc, groups.len);

    for (groups) |group| {
        if (group.label) |label| tabs.appendAssumeCapacity(.{ .label = label, .state = group.state });
        for (group.catalog) |entry| {
            const id = try mem_utils.dupe(alloc, entry.id);
            items.appendAssumeCapacity(.{
                .id = id,
                .provider = group.label orelse modelProvider(id),
                .active = group.active,
                .capabilities = model_capabilities.resolveCapabilities(
                    id,
                    model_catalog_metadata.fromCatalogEntry(entry),
                ),
            });
        }
    }

    menu.clearSnapshot(alloc);
    menu.items = items;
    menu.tabs = tabs;
    menu.load_state = .ready;
}

fn modelProvider(model: []const u8) []const u8 {
    const slash = std.mem.findScalar(u8, model, '/') orelse return "";
    return model[0..slash];
}

fn findCatalogModel(catalog: []const model_catalog.ModelCatalogEntry, model: []const u8) ?*const model_catalog.ModelCatalogEntry {
    for (catalog) |*entry| {
        if (std.mem.eql(u8, entry.id, model)) return entry;
    }
    return null;
}

fn waitForWarmup(runtime: *Runtime) !void {
    if (runtime.thread) |thread| {
        runtime.thread = null;
        thread.join();
    }

    try std.testing.expect(!runtime.isLoading());
    try std.testing.expect(!runtime.isFailed());
}

fn authenticatedCatalogAccess(credential: []const u8) credentials.CatalogAccess {
    return credentials.catalogAccessForCredential(.configured, credential);
}

fn testCatalog(alloc: Allocator, model_id: []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    const id = try mem_utils.dupe(alloc, model_id);
    errdefer mem_utils.free(alloc, id);
    const model_type = try mem_utils.dupe(alloc, "language");
    errdefer mem_utils.free(alloc, model_type);
    try entries.append(alloc, .{ .id = id, .model_type = model_type });
    return entries;
}

/// Fake catalog endpoint. `first_failure` fails only the first fetch; an empty
/// `model_id` yields an empty catalog. The last credential it saw is recorded.
const FakeCatalog = struct {
    first_failure: ?model_catalog.Failure = null,
    model_id: []const u8 = "",
    calls: usize = 0,
    credential: [32]u8 = undefined,
    credential_len: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *FakeCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        const credential = input.access.authorizationCredential() orelse "";
        std.debug.assert(credential.len <= self.credential.len);
        @memcpy(self.credential[0..credential.len], credential);
        self.credential_len = credential.len;
        if (self.calls == 1) {
            if (self.first_failure) |failure| return .{ .failure = failure };
        }
        if (self.model_id.len > 0) return .{ .catalog = try testCatalog(alloc, self.model_id) };
        return .{ .catalog = .empty };
    }

    fn provider(self: *FakeCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

test "model cache projects anonymous fallback provenance for 401 and 403" {
    for ([_]std.http.Status{ .unauthorized, .forbidden }) |status| {
        var runtime = Runtime.init(std.testing.allocator, "/v1/models");
        defer runtime.deinit();
        var provider = FakeCatalog{
            .first_failure = .{ .category = .authentication, .http_status = status },
            .model_id = "public/fallback",
        };

        try runtime.startWarmupAt(provider.provider(), authenticatedCatalogAccess("rejected-key"), 10_000);
        try waitForWarmup(&runtime);

        const provenance = runtime.outcome.loaded.?;
        try std.testing.expectEqual(model_catalog.AccessLevel.public_only, provenance.access.level);
        try std.testing.expectEqual(credentials.Source.configured, provenance.access.source.?);
        try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, provenance.access.public_only_reason.?);
        try std.testing.expect(provenance.access.private_models_may_be_hidden);
        try std.testing.expect(provenance.anonymous_fallback_used);
        try std.testing.expectEqual(model_catalog.FailureCategory.authentication, provenance.fallback_failure.?.category);
        try std.testing.expectEqual(status, provenance.fallback_failure.?.http_status.?);
        try std.testing.expect(runtime.outcome.last_failure == null);

        try runtime.openMenu();
        try std.testing.expectEqual(model_catalog.AccessLevel.public_only, runtime.menu.catalog_state.access_level.?);
        try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, runtime.menu.catalog_state.public_only_reason.?);
        try std.testing.expect(runtime.menu.catalog_state.private_models_hidden);
        try std.testing.expectEqual(model_catalog.FailureCategory.authentication, runtime.menu.catalog_state.failure.?.category);
        try std.testing.expect(!runtime.menu.catalog_state.failure.?.retryable);

        try runtime.startWarmupAt(provider.provider(), authenticatedCatalogAccess("rejected-key"), 10_000);
        try std.testing.expectEqual(@as(usize, 2), provider.calls);
    }
}

test "model cache catalog auth refresh preserves the last public catalog" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.catalog = try testCatalog(std.testing.allocator, "public/original");
    runtime.outcome.loaded = .{
        .access = .init(.{ .public_only = .no_credential }),
    };
    runtime.state = .ready;
    runtime.reset();

    var refresh_provider = FakeCatalog{ .first_failure = .{
        .category = .authentication,
        .http_status = .forbidden,
    } };
    try runtime.startWarmupAt(refresh_provider.provider(), authenticatedCatalogAccess("rejected-key"), 10_000);
    try waitForWarmup(&runtime);

    try std.testing.expectEqual(@as(usize, 2), refresh_provider.calls);
    try std.testing.expectEqual(model_catalog.FailureCategory.authentication, runtime.outcome.last_failure.?.failure.category);
    try std.testing.expectEqual(std.http.Status.forbidden, runtime.outcome.last_failure.?.failure.http_status.?);
    try std.testing.expect(runtime.outcome.last_failure.?.anonymous_fallback_used);
    try runtime.openMenu();
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.authenticated_credential_rejected,
        runtime.menu.catalog_state.public_only_reason.?,
    );
    runtime.closeMenu();
    runtime.reset();
    var failed_provider = FakeCatalog{ .first_failure = .{
        .category = .transport,
        .retryable = true,
    } };
    try runtime.startWarmupAt(failed_provider.provider(), authenticatedCatalogAccess("test-key"), 10_000);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 1), failed_provider.calls);
    try std.testing.expectEqual(model_catalog.AccessLevel.public_only, runtime.outcome.loaded.?.access.level);
    try std.testing.expect(runtime.outcome.loaded.?.access.source == null);
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.no_credential, runtime.outcome.loaded.?.access.public_only_reason.?);
    try std.testing.expect(runtime.outcome.loaded.?.access.private_models_may_be_hidden);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, runtime.outcome.last_failure.?.failure.category);
    try std.testing.expect(runtime.outcome.last_failure.?.failure.retryable);
    try runtime.openMenu();
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.no_credential, runtime.menu.catalog_state.public_only_reason.?);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, runtime.menu.catalog_state.failure.?.category);
    try std.testing.expect(runtime.menu.catalog_state.failure.?.retryable);
    runtime.closeMenu();
    try runtime.startWarmupAt(failed_provider.provider(), authenticatedCatalogAccess("test-key"), 10_999);
    try std.testing.expectEqual(@as(usize, 1), failed_provider.calls);
    try runtime.startWarmupAt(failed_provider.provider(), authenticatedCatalogAccess("test-key"), 11_000);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 2), failed_provider.calls);
    try std.testing.expect(runtime.outcome.last_failure == null);
    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqualStrings("public/original", snapshot.items[0]);
}

test "model cache refetches effective access across credential changes" {
    const public_access: credentials.CatalogAccess = .{ .public_only = .no_credential };
    const key_a_access = authenticatedCatalogAccess("key-a");
    const key_b_access = authenticatedCatalogAccess("key-b");
    const cases = [_]struct { access: credentials.CatalogAccess, model_id: []const u8 }{
        .{ .access = public_access, .model_id = "public/original" },
        .{ .access = key_a_access, .model_id = "private/key-a" },
        .{ .access = key_b_access, .model_id = "private/key-b" },
    };

    var provider = FakeCatalog{};
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();

    for (cases, 0..) |case, index| {
        if (index > 0) runtime.reset();
        provider.model_id = case.model_id;
        try runtime.startWarmupAt(provider.provider(), case.access, 10_000);
        try waitForWarmup(&runtime);

        const expected_access = model_catalog.AccessMetadata.init(case.access);
        try std.testing.expectEqual(expected_access.level, runtime.outcome.loaded.?.access.level);
        try std.testing.expectEqual(expected_access.public_only_reason, runtime.outcome.loaded.?.access.public_only_reason);
        try std.testing.expectEqualStrings(case.access.authorizationCredential() orelse "", provider.credential[0..provider.credential_len]);
        var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
        defer collections.freeStringList(std.testing.allocator, &snapshot);
        try std.testing.expectEqualStrings(case.model_id, snapshot.items[0]);
    }

    try std.testing.expectEqual(@as(usize, cases.len), provider.calls);
}

fn singleGroup(catalog: []const model_catalog.ModelCatalogEntry) CatalogGroup {
    return .{ .label = null, .catalog = catalog, .state = .ready, .active = true };
}

test "model menu snapshot construction cleans every allocation failure" {
    const backing = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-5"), .model_type = @constCast("language") },
        .{ .id = @constCast("anthropic/claude-opus-4.8"), .model_type = @constCast("language") },
    };

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var menu: menu_models.ModelMenu = .{};
    try hydrateMenuSnapshot(probe.allocator(), &menu, &.{singleGroup(&entries)});
    menu.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        var failed_menu: menu_models.ModelMenu = .{};
        if (hydrateMenuSnapshot(failing.allocator(), &failed_menu, &.{singleGroup(&entries)})) {
            failed_menu.deinit(failing.allocator());
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "peer providers load with only their own credential and unkeyed peers keep metadata models" {
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try @import("../../auth/provider_keys.zig").put(alloc, "a", "key-for-a");

    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"a":{"protocol":"openai-chat-completions","base_url":"http://localhost:1/v1","auth":{"type":"bearer"}},
        \\ "b":{"protocol":"openai-chat-completions","base_url":"http://localhost:2/v1","auth":{"type":"bearer"}}}
    );
    defer registry.deinit(alloc);
    var a = FakeCatalog{ .model_id = "a-model" };
    var b = FakeCatalog{ .model_id = "b-metadata-model" };

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    try runtime.startPeerWarmupAt("active", &.{
        .{ .label = "a", .provider = a.provider(), .definition = &registry.definitions[0] },
        .{ .label = "b", .provider = b.provider(), .definition = &registry.definitions[1] },
    }, 10_000);
    runtime.peer_thread.?.join();
    runtime.peer_thread = null;
    try std.testing.expect(!runtime.peer_running.load(.seq_cst));

    try std.testing.expectEqualStrings("key-for-a", a.credential[0..a.credential_len]);
    try std.testing.expectEqualStrings("", b.credential[0..b.credential_len]);

    runtime.state = .ready;
    try runtime.openMenu();
    try std.testing.expectEqual(@as(usize, 3), runtime.menu.tabs.items.len);
    try std.testing.expectEqual(menu_models.ProviderTab.State.ready, runtime.menu.tabs.items[1].state);
    try std.testing.expectEqual(menu_models.ProviderTab.State.no_key, runtime.menu.tabs.items[2].state);
    try std.testing.expectEqualStrings("b-metadata-model", runtime.menu.itemAt(1).?.id);

    // The same provider set is not refetched until the refresh interval passes.
    try runtime.startPeerWarmupAt("active", &.{
        .{ .label = "a", .provider = a.provider(), .definition = &registry.definitions[0] },
        .{ .label = "b", .provider = b.provider(), .definition = &registry.definitions[1] },
    }, 10_000 + peer_refresh_ms - 1);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    // A provider switch drops the peers so the next warmup rebuilds them.
    runtime.resetForProviderChange();
    try std.testing.expectEqual(@as(usize, 0), runtime.peers.items.len);
}

test "model cache request resolution distinguishes readiness miss failure idle and cancellation" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();

    {
        const id = try alloc.dupe(u8, "provider/new-reasoning-model");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.append(alloc, types.ReasoningEffort.literal("future-tier"));
        try runtime.catalog.append(alloc, .{
            .id = id,
            .model_type = model_type,
            .has_reasoning = true,
            .reasoning_efforts = efforts,
        });
    }
    runtime.state = .ready;

    var cancel_flag = std.atomic.Value(bool).init(false);
    const ready = try runtime.resolveForRequest("provider/new-reasoning-model", &cancel_flag);
    try std.testing.expect(model_capabilities.reasoningEffortSupported(ready, types.ReasoningEffort.literal("future-tier")));
    try std.testing.expect(!model_capabilities.reasoningEffortSupported(ready, types.ReasoningEffort.literal("max")));

    const missing = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!missing.supports_fast_mode);
    try std.testing.expectEqual(@as(usize, 0), missing.reasoning_efforts.len);

    runtime.state = .idle;
    const idle = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!idle.supports_fast_mode);
    try std.testing.expectEqual(@as(usize, 0), idle.reasoning_efforts.len);

    runtime.state = .failed;
    const failed = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!failed.supports_fast_mode);

    const ReadyTransition = struct {
        cache: *Runtime,
        entered: std.Io.Event = .unset,
        ready: std.Io.Event = .unset,

        fn wait(self: *@This()) error{Cancelled}!void {
            self.entered.set(io_mod.getIo());
            self.ready.waitUncancelable(io_mod.getIo());
        }

        fn run(self: *@This()) void {
            // A broken early fallback must fail an assertion rather than hang
            // cleanup forever waiting for a request that never entered wait.
            self.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch return;
            self.cache.mutex.lockUncancelable(io_mod.getIo());
            self.cache.state = .ready;
            self.cache.mutex.unlock(io_mod.getIo());
            self.ready.set(io_mod.getIo());
        }
    };
    runtime.state = .loading;
    var transition = ReadyTransition{ .cache = &runtime };
    const transition_thread = try io_mod.spawnThread(.{}, ReadyTransition.run, .{&transition});
    const warmed = blk: {
        defer transition_thread.join();
        break :blk try runtime.resolveForRequestWithWait("provider/new-reasoning-model", &cancel_flag, &transition);
    };
    try std.testing.expect(model_capabilities.reasoningEffortSupported(warmed, types.ReasoningEffort.literal("future-tier")));

    runtime.state = .loading;
    cancel_flag.store(true, .seq_cst);
    try std.testing.expectError(
        error.Cancelled,
        runtime.resolveForRequest("provider/new-reasoning-model", &cancel_flag),
    );
    runtime.state = .ready;
}

test "host model cache snapshots retain admitted metadata after provider invalidation" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    var input = try testCatalog(alloc, "model-owned");
    defer model_catalog.freeModelCatalog(alloc, &input);
    input.items[0].supports_fast_mode = true;
    input.items[0].fast_mode_known = true;
    try input.items[0].reasoning_efforts.append(alloc, types.ReasoningEffort.literal("high"));
    try runtime.adoptSnapshot(authenticatedCatalogAccess("snapshot-key"), "local", input.items);
    var snapshot = try runtime.snapshotCatalog(alloc);
    defer snapshot.deinit(alloc);
    runtime.resetForProviderChange();
    try std.testing.expectEqual(@as(usize, 1), snapshot.catalog.items.len);
    try std.testing.expectEqualStrings("model-owned", snapshot.catalog.items[0].id);
    try std.testing.expectEqualStrings("local", snapshot.sources[0]);
    try std.testing.expect(snapshot.catalog.items[0].supports_fast_mode);
    try std.testing.expect(snapshot.catalog.items[0].fast_mode_known);
    try std.testing.expectEqualSlices(types.ReasoningEffort, &.{types.ReasoningEffort.literal("high")}, snapshot.catalog.items[0].reasoning_efforts.items);
}

test "host model cache snapshot retains rejected credential visibility guidance" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    var provider = FakeCatalog{ .first_failure = .{ .category = .authentication, .http_status = .unauthorized }, .model_id = "public/fallback" };
    try runtime.startWarmupAt(provider.provider(), authenticatedCatalogAccess("rejected-key"), 10_000);
    try waitForWarmup(&runtime);
    try runtime.startPeerWarmup("local", &.{});
    var published = try runtime.snapshotCatalog(alloc);
    defer published.deinit(alloc);
    try std.testing.expect(published.private_models_hidden);
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, published.public_only_reason.?);
    try std.testing.expectEqualStrings("local", published.sources[0]);
}

test "model cache hydrates fresh cached active and peer catalogs synchronously without network threads" {
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try @import("../../auth/provider_keys.zig").put(alloc, "peer-a", "key-a");

    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"peer-a":{"protocol":"openai-chat-completions","base_url":"http://localhost:1/v1","auth":{"type":"bearer"}}}
    );
    defer registry.deinit(alloc);

    const CachedFake = struct {
        model_id: []const u8,
        fresh: bool,
        fetch_calls: std.atomic.Value(usize) = .init(0),

        fn fetch(raw: ?*anyopaque, a: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.fetch_calls.fetchAdd(1, .seq_cst);
            return .{ .catalog = try testCatalog(a, "refreshed-model") };
        }

        fn lookupCached(raw: ?*anyopaque, a: Allocator, _: model_catalog.FetchInput) Allocator.Error!?model_catalog.CachedLookup {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return .{ .catalog = try testCatalog(a, self.model_id), .fresh = self.fresh };
        }

        fn provider(self: *@This()) model_catalog.Provider {
            return .{ .context = self, .fetch_fn = fetch, .lookup_cached_fn = lookupCached };
        }
    };

    var active = CachedFake{ .model_id = "cached-active", .fresh = true };
    var peer = CachedFake{ .model_id = "cached-peer", .fresh = true };
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();

    try runtime.startWarmupAt(active.provider(), authenticatedCatalogAccess("key-active"), 10_000);
    try runtime.startPeerWarmupAt("main", &.{
        .{ .label = "peer-a", .provider = peer.provider(), .definition = &registry.definitions[0] },
    }, 10_000);

    try std.testing.expect(runtime.thread == null);
    try std.testing.expect(runtime.peer_thread == null);
    try std.testing.expectEqual(@as(usize, 0), active.fetch_calls.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), peer.fetch_calls.load(.seq_cst));

    var snap = try runtime.snapshotCatalog(alloc);
    defer snap.deinit(alloc);
    try std.testing.expect(!snap.loading);
    try std.testing.expectEqual(@as(usize, 2), snap.catalog.items.len);
    try std.testing.expectEqualStrings("cached-active", snap.catalog.items[0].id);
    try std.testing.expectEqualStrings("peer-a/cached-peer", snap.catalog.items[1].id);
}

test "peer providers fetch concurrently across bounded workers" {
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try @import("../../auth/provider_keys.zig").put(alloc, "p1", "k1");
    try @import("../../auth/provider_keys.zig").put(alloc, "p2", "k2");

    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"p1":{"protocol":"openai-chat-completions","base_url":"http://localhost:1/v1","auth":{"type":"bearer"}},
        \\ "p2":{"protocol":"openai-chat-completions","base_url":"http://localhost:2/v1","auth":{"type":"bearer"}}}
    );
    defer registry.deinit(alloc);

    const Barrier = struct {
        arrived: std.atomic.Value(usize) = .init(0),
        both_entered: std.Io.Event = .unset,

        fn fetch(raw: ?*anyopaque, a: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.arrived.fetchAdd(1, .seq_cst) + 1 >= 2) {
                self.both_entered.set(io_mod.getIo());
            } else {
                // Only succeeds if a second worker enters concurrently.
                self.both_entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
            }
            return .{ .catalog = try testCatalog(a, "concurrent-model") };
        }

        fn provider(self: *@This()) model_catalog.Provider {
            return .{ .context = self, .fetch_fn = fetch };
        }
    };

    var barrier = Barrier{};
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    try runtime.startPeerWarmupAt("active", &.{
        .{ .label = "p1", .provider = barrier.provider(), .definition = &registry.definitions[0] },
        .{ .label = "p2", .provider = barrier.provider(), .definition = &registry.definitions[1] },
    }, 10_000);
    runtime.peer_thread.?.join();
    runtime.peer_thread = null;
    try std.testing.expect(barrier.both_entered.isSet());
    try std.testing.expectEqual(@as(usize, 2), barrier.arrived.load(.seq_cst));
}
