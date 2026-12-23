const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const generation_fact_codec = @import("generation_fact_codec.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const credential_authority = @import("../auth/credential_authority.zig");
pub const usage_report = @import("usage_report.zig");
const forecast_mod = @import("../progress/forecast.zig");

pub const FeatureOrigin = usage_report.FeatureOrigin;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_models: usize = 32;
const max_pending_generations: usize = 16;
const max_publication_backlog: usize = 16;
const max_usage_incidents: usize = 16;
const max_model_bytes: usize = 1024;
const max_origin_bytes: usize = 2048;
const max_team_bytes: usize = 255;
const max_identifier_bytes: usize = 8 * 1024;
const max_active_invocations: usize = 64;
const shutdown_reconciliation_budget_ms: usize = 250;
pub const max_snapshot_bytes: usize = 256 * 1024;

/// Completeness of the saved billing window rendered by `/cost`.
pub const Availability = enum {
    /// Every billable invocation has an authoritative generation record.
    complete,
    /// Known generation identities still require reconciliation.
    pending,
    /// Billing may have occurred without a recoverable authoritative record.
    incomplete,
};

/// Billing consequence of one logical Gateway invocation across retries.
pub const DeliveryOutcome = enum {
    /// Delivery was proven not to create a billable generation.
    unbilled,
    /// A validated generation identity can be reconciled.
    observed_generation,
    /// Delivery succeeded but no usable generation identity was returned.
    possibly_billed_without_identity,
    /// Transport evidence cannot prove whether a billable generation was created.
    ambiguous_delivery,
};

/// Host-owned durable sink. Its context and allocator remain borrowed until
/// the sink is unset; `persist` must not retain the snapshot, checkpoint, or
/// reconfigure the sink.
pub const UsageCheckpointSink = struct {
    context: *anyopaque,
    allocator: Allocator,
    persist: *const fn (context: *anyopaque, snapshot: Snapshot) anyerror!void,
};

/// Host-owned local-profile publication sink. The callback receives a borrowed
/// event and must return only after it is durably accepted or deduplicated.
pub const ProfilePublicationSink = struct {
    context: *anyopaque,
    allocator: Allocator,
    publish: *const fn (
        context: *anyopaque,
        event: usage_report.ProfileEvent,
    ) anyerror!void,
};

const ProfilePublicationBatch = struct {
    pending: []usage_report.PendingMarker,
    incidents: []usage_report.Incident,
    facts: []usage_report.GenerationFact,
    checkpoint_changed: bool,

    fn deinit(self: *ProfilePublicationBatch, alloc: Allocator) void {
        for (self.pending) |*marker| marker.deinit(alloc);
        mem_utils.free(alloc, self.pending);
        mem_utils.free(alloc, self.incidents);
        for (self.facts) |*fact| fact.deinit(alloc);
        mem_utils.free(alloc, self.facts);
        self.* = undefined;
    }
};

/// One admitted provider invocation. `begin` durably reserves it before network I/O;
/// every successful reservation must terminate through `fail` or `complete`.
pub const InvocationObservation = struct {
    usage: ?*Usage,
    sequence: u64 = 0,
    feature_origin: FeatureOrigin,
    started_at_ms: i64,
    /// Host request classification only; billing attribution stays unchanged.
    cache_rate_eligible: bool = true,

    pub fn begin(usage: ?*Usage, feature_origin: FeatureOrigin) !InvocationObservation {
        return .{
            .usage = usage,
            .sequence = if (usage) |ledger| try ledger.reserveInvocationDurably(feature_origin) else 0,
            .feature_origin = feature_origin,
            .started_at_ms = if (usage) |ledger| ledger.clock_ms() else 0,
        };
    }

    pub fn fail(self: InvocationObservation, outcome: DeliveryOutcome) !void {
        const ledger = self.usage orelse return;
        try ledger.finishInvocationDurably(self.sequence, self.elapsedMs(), outcome);
    }

    /// Records provider measurements independently of catalog price availability.
    /// Unknown cost stays null in the durable generation fact.
    pub fn complete(
        self: InvocationObservation,
        alloc: Allocator,
        model: []const u8,
        completion: types.ModelCompletion,
        usage_outcome: stream_provider.UsageOutcome,
        price: ?TokenPrice,
    ) !void {
        const ledger = self.usage orelse return;
        if (self.feature_origin == .general) {
            ledger.observeContextUsage(self.sequence, completion.usage);
            if (self.cache_rate_eligible) ledger.observeCacheUsage(self.sequence, completion.usage);
        }
        switch (usage_outcome) {
            .unavailable => |availability| {
                const delivery: DeliveryOutcome = switch (availability) {
                    .unbilled => .unbilled,
                    .possibly_billed => if (completion.delivery_ambiguous)
                        .ambiguous_delivery
                    else
                        .possibly_billed_without_identity,
                };
                if (delivery != .unbilled) {
                    const cost = if (delivery == .possibly_billed_without_identity)
                        if (price) |value|
                            if (self.feature_origin == .general or hasCompleteTokenPrices(completion.usage, value))
                                estimateCost(completion.usage, value)
                            else
                                null
                        else
                            null
                    else
                        null;
                    if (measuredBilling(model, completion.usage, cost, ledger.clock_ms())) |billing| {
                        try self.finishMeasured(alloc, billing, if (cost != null) .observed_generation else delivery);
                        return;
                    }
                }
                try ledger.finishInvocationDurably(self.sequence, self.elapsedMs(), delivery);
                if (delivery == .possibly_billed_without_identity) {
                    telemetry.log(.warn, "session", .{}, "usage billing incomplete sequence={d} reason=generation_identity_missing", .{self.sequence});
                }
                return;
            },
            .exact, .deferred => {},
        }
        const delivery: DeliveryOutcome = if (completion.delivery_ambiguous)
            .ambiguous_delivery
        else if (!completion.generation_metadata_invalid)
            .observed_generation
        else
            .possibly_billed_without_identity;
        if (completion.generation_metadata_invalid) {
            try ledger.finishInvocationDurably(self.sequence, self.elapsedMs(), delivery);
            telemetry.log(.warn, "session", .{}, "usage generation ignored sequence={d} metadata_invalid=true", .{self.sequence});
            return;
        }
        switch (usage_outcome) {
            .exact => |provider| {
                const generation_id = completion.generation_id orelse {
                    try ledger.finishInvocationDurably(
                        self.sequence,
                        self.elapsedMs(),
                        if (completion.delivery_ambiguous)
                            .ambiguous_delivery
                        else
                            .possibly_billed_without_identity,
                    );
                    telemetry.log(.warn, "session", .{}, "usage billing incomplete sequence={d} reason=generation_identity_missing", .{self.sequence});
                    return;
                };
                const billing = completion.billing orelse {
                    try ledger.finishInvocationDurably(
                        self.sequence,
                        self.elapsedMs(),
                        if (completion.delivery_ambiguous)
                            .ambiguous_delivery
                        else
                            .possibly_billed_without_identity,
                    );
                    telemetry.log(.warn, "session", .{}, "usage billing incomplete sequence={d} reason=exact_usage_missing", .{self.sequence});
                    return;
                };
                const accepted = try ledger.finishExactInvocationDurably(
                    alloc,
                    self.sequence,
                    self.elapsedMs(),
                    delivery,
                    provider,
                    generation_id,
                    billing,
                );
                if (!accepted) return;
                telemetry.log(.info, "session", .{}, "usage exact generation settled sequence={d} id={s}", .{ self.sequence, generation_id });
            },
            .deferred => |reference| {
                const accepted = try ledger.finishDeferredInvocationDurably(
                    alloc,
                    self.sequence,
                    self.elapsedMs(),
                    delivery,
                    reference,
                );
                if (!accepted) return;
                telemetry.log(.info, "session", .{}, "usage generation queued sequence={d} id={s}", .{ self.sequence, reference.generation_id });
                ledger.scheduleProfilePublicationDrain();
            },
            .unavailable => unreachable,
        }
    }

    /// Uses the same durable settlement/publication path for measured tokens,
    /// with either an estimated cost or an explicitly unknown cost. Provider
    /// response IDs may repeat (local servers), so each measurement gets a
    /// fresh identity; the invocation sequence prevents duplicate settlement.
    fn finishMeasured(
        self: InvocationObservation,
        alloc: Allocator,
        billing: types.ProviderBilling,
        delivery: DeliveryOutcome,
    ) !void {
        const ledger = self.usage.?;
        var random_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const external_id = std.fmt.bytesToHex(random_bytes, .lower);
        const accepted = try ledger.finishExactInvocationDurably(
            alloc,
            self.sequence,
            self.elapsedMs(),
            delivery,
            model_provider.ProviderId.unselected,
            &external_id,
            billing,
        );
        if (!accepted) return;
        telemetry.log(.info, "session", .{}, "usage measured generation settled sequence={d} model={s} cost={any}", .{ self.sequence, billing.model, billing.total_cost });
    }

    fn elapsedMs(self: InvocationObservation) u64 {
        const ended_at_ms = if (self.usage) |ledger| ledger.clock_ms() else self.started_at_ms;
        if (ended_at_ms <= self.started_at_ms) return 0;
        return @intCast(ended_at_ms - self.started_at_ms);
    }
};

/// Catalog prices in USD per million tokens. Zero means unknown; unknown
/// cache prices fall back to the input price.
pub const TokenPrice = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
};

/// Estimated USD cost of `usage` at `price`, or null when the usage carries
/// no tokens or the price yields no positive finite cost. `input_tokens`
/// includes cache reads and writes, which are priced at their own rates.
pub fn estimateCost(usage: types.Usage, price: TokenPrice) ?f64 {
    if (usage.input_tokens == null and usage.output_tokens == null) return null;
    const input: f64 = @floatFromInt(usage.input_tokens orelse 0);
    const output: f64 = @floatFromInt(usage.output_tokens orelse 0);
    const cache_read: f64 = @floatFromInt(usage.cache_read_tokens orelse 0);
    const cache_write: f64 = @floatFromInt(usage.cache_write_tokens orelse 0);
    const uncached = @max(input - cache_read - cache_write, 0);
    const cache_read_price = if (price.cache_read > 0) price.cache_read else price.input;
    const cache_write_price = if (price.cache_write > 0) price.cache_write else price.input;
    const cost = (uncached * price.input + cache_read * cache_read_price +
        cache_write * cache_write_price + output * price.output) / 1e6;
    if (!std.math.isFinite(cost) or cost <= 0) return null;
    return cost;
}

fn hasCompleteTokenPrices(usage: types.Usage, price: TokenPrice) bool {
    const input = usage.input_tokens orelse return false;
    const output = usage.output_tokens orelse return false;
    const cache_read = usage.cache_read_tokens orelse 0;
    const cache_write = usage.cache_write_tokens orelse 0;
    return (input -| cache_read -| cache_write == 0 or price.input > 0) and
        (output == 0 or price.output > 0) and
        (cache_read == 0 or price.cache_read > 0) and
        (cache_write == 0 or price.cache_write > 0);
}

/// Borrows the requested model identity; measurements do not imply a known cost.
fn measuredBilling(model: []const u8, usage: types.Usage, cost: ?f64, created_at_ms: i64) ?types.ProviderBilling {
    if (usage.input_tokens == null and usage.output_tokens == null and
        usage.cache_read_tokens == null and usage.cache_write_tokens == null and
        usage.reasoning_tokens == null) return null;
    const input_tokens = usage.input_tokens orelse 0;
    const output_tokens = usage.output_tokens orelse 0;
    return .{
        .created_at_ms = @max(created_at_ms, 0),
        .model = model,
        .total_cost = cost,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = usage.cache_read_tokens orelse 0,
        .cache_write_tokens = usage.cache_write_tokens orelse 0,
        .reasoning_tokens = usage.reasoning_tokens,
        .billable_web_search_calls = 0,
        .estimated = cost != null,
    };
}

const GenerationRecord = struct {
    id: []const u8,
    created_at_ms: i64 = 0,
    model: []const u8,
    total_cost: ?f64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64 = null,
    billable_web_search_calls: u64,
    estimated: bool = false,
};

pub const ModelAggregate = struct {
    model: []u8,
    first_sequence: u64,
    total_cost: f64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    reasoning_tokens: ?u64 = null,
    request_count: ?u64 = null,
    billable_web_search_calls: u64 = 0,
    /// Some of `total_cost` is a catalog-price estimate.
    cost_estimated: bool = false,

    fn deinit(self: *ModelAggregate, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }

    fn dupe(self: ModelAggregate, alloc: Allocator) Allocator.Error!ModelAggregate {
        return .{
            .model = try mem_utils.dupe(alloc, self.model),
            .first_sequence = self.first_sequence,
            .total_cost = self.total_cost,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_write_tokens = self.cache_write_tokens,
            .reasoning_tokens = self.reasoning_tokens,
            .request_count = self.request_count,
            .billable_web_search_calls = self.billable_web_search_calls,
            .cost_estimated = self.cost_estimated,
        };
    }
};

pub const PendingGeneration = struct {
    id: []u8,
    sequence: u64,
    provider: model_provider.ProviderId = .unselected,
    origin: []u8,
    team: ?[]u8,
    credential_source: ?types.CredentialSource = null,
    credential_identity: ?credential_authority.Identity = null,
    account_id: ?[]u8 = null,
    observed_at_ms: ?i64 = null,
    feature_origin: FeatureOrigin = .general,

    fn deinit(self: *PendingGeneration, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.origin);
        if (self.team) |team| mem_utils.free(alloc, team);
        if (self.account_id) |account_id| mem_utils.free(alloc, account_id);
        self.* = undefined;
    }

    fn dupe(self: PendingGeneration, alloc: Allocator) Allocator.Error!PendingGeneration {
        const id = try mem_utils.dupe(alloc, self.id);
        errdefer mem_utils.free(alloc, id);
        const origin = try mem_utils.dupe(alloc, self.origin);
        errdefer mem_utils.free(alloc, origin);
        const team = if (self.team) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (team) |value| mem_utils.free(alloc, value);
        const account_id = if (self.account_id) |value| try mem_utils.dupe(alloc, value) else null;
        return .{
            .id = id,
            .sequence = self.sequence,
            .provider = self.provider,
            .origin = origin,
            .team = team,
            .credential_source = self.credential_source,
            .credential_identity = self.credential_identity,
            .account_id = account_id,
            .observed_at_ms = self.observed_at_ms,
            .feature_origin = self.feature_origin,
        };
    }
};

pub const Snapshot = struct {
    billing: Availability,
    api_duration_complete: bool,
    wall_duration_complete: bool,
    code_complete: bool,
    next_sequence: u64,
    settled_through_sequence: u64,
    api_duration_ms: u64,
    wall_duration_ms: u64,
    total_cost: f64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64 = null,
    request_count: ?u64 = null,
    billable_web_search_calls: u64,
    cost_estimated: bool = false,
    lines_added: u64,
    lines_removed: u64,
    models: []ModelAggregate,
    pending: []PendingGeneration,
    publication_backlog: []usage_report.GenerationFact = &.{},
    incidents: []usage_report.Incident = &.{},
    origins: usage_report.OriginUsages = .initFill(.{}),
    cache_coverage: forecast_mod.CacheCoverage = .{},
    // Process-local acknowledgement only; never serialized or restored.
    checkpoint_revision: ?u64 = null,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        for (self.models) |*model| model.deinit(alloc);
        mem_utils.free(alloc, self.models);
        for (self.pending) |*generation| generation.deinit(alloc);
        mem_utils.free(alloc, self.pending);
        for (self.publication_backlog) |*fact| fact.deinit(alloc);
        mem_utils.free(alloc, self.publication_backlog);
        mem_utils.free(alloc, self.incidents);
        self.* = undefined;
    }
};

/// True when a durable session can still contribute profile usage that is not
/// proven present in the profile ledger.
pub fn needsProfileRecovery(snapshot: Snapshot) bool {
    return snapshot.settled_through_sequence != snapshot.next_sequence - 1 or
        snapshot.pending.len > 0 or
        snapshot.publication_backlog.len > 0 or
        snapshot.incidents.len > 0;
}

pub const Usage = struct {
    mutex: std.Io.Mutex = .init,
    checkpoint_mutex: std.Io.Mutex = .init,
    checkpoint_sink: ?UsageCheckpointSink = null,
    publication_mutex: std.Io.Mutex = .init,
    publication_sink: ?ProfilePublicationSink = null,
    clock_ms: *const fn () i64 = io_mod.milliTimestamp,
    billing: Availability,
    api_duration_complete: bool,
    wall_duration_complete: bool,
    code_complete: bool,
    next_sequence: u64 = 1,
    settled_through_sequence: u64 = 0,
    api_duration_ms: u64 = 0,
    wall_duration_ms: u64 = 0,
    active_started_at_ms: i64 = 0,
    active_sequences: [max_active_invocations]struct { sequence: u64, feature_origin: FeatureOrigin, cache_observed: bool = false } = undefined,
    active_sequence_count: usize = 0,
    total_cost: f64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    reasoning_tokens: ?u64,
    request_count: ?u64,
    billable_web_search_calls: u64 = 0,
    cost_estimated: bool = false,
    origins: usage_report.OriginUsages = .initFill(.{}),
    latest_context_sequence: u64 = 0,
    latest_context_used: ?u64 = null,
    cache_coverage: forecast_mod.CacheCoverage = .{},
    cache_turn_id: ?u64 = null,
    turn_cache_coverage: forecast_mod.CacheCoverage = .{},
    lines_added: u64 = 0,
    lines_removed: u64 = 0,
    models: std.ArrayList(ModelAggregate) = .empty,
    pending: std.ArrayList(PendingGeneration) = .empty,
    publication_backlog: std.ArrayList(usage_report.GenerationFact) = .empty,
    incidents: [max_usage_incidents]usage_report.Incident = undefined,
    incident_count: usize = 0,
    root_checkpoints: std.ArrayList(struct { turn_id: u64, snapshot: Snapshot }) = .empty,
    checkpoint_revision: u64 = 0,
    dirty: bool = false,
    reconciliation_mutex: std.Io.Mutex = .init,
    reconciliation_thread: ?std.Thread = null,
    reconciliation_done: std.atomic.Value(bool) = .init(true),
    reconciliation_cancel: std.atomic.Value(bool) = .init(false),
    reconciliation_work_epoch: std.atomic.Value(u64) = .init(0),
    reconciliation_key_digest: ?[Sha256.digest_length]u8 = null,
    reconciliation_authority: ?ReconciliationAuthority = null,
    reconciliation_credential_blocked: bool = false,
    publication_drain_mutex: std.Io.Mutex = .init,
    publication_drain_thread: ?std.Thread = null,
    publication_drain_done: std.atomic.Value(bool) = .init(true),
    publication_drain_cancel: std.atomic.Value(bool) = .init(false),
    publication_drain_epoch: std.atomic.Value(u64) = .init(0),

    pub fn initFresh() Usage {
        return .{
            .billing = .complete,
            .api_duration_complete = true,
            .wall_duration_complete = true,
            .code_complete = true,
            .reasoning_tokens = 0,
            .request_count = 0,
        };
    }

    pub fn deinit(self: *Usage, alloc: Allocator) void {
        self.stopReconciliation();
        self.stopPublicationDrain();
        self.clearOwned(alloc);
        self.* = undefined;
    }

    pub fn resetFresh(self: *Usage, alloc: Allocator) void {
        self.stopReconciliation();
        self.stopPublicationDrain();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.pending.items.len > 0 or self.active_sequence_count > 0) {
            telemetry.log(.warn, "session", .{}, "usage reset drops live state pending={d} active={d}", .{ self.pending.items.len, self.active_sequence_count });
        }
        self.clearOwnedUnlocked(alloc);
        self.billing = .complete;
        self.api_duration_complete = true;
        self.wall_duration_complete = true;
        self.code_complete = true;
        self.next_sequence = 1;
        self.settled_through_sequence = 0;
        self.api_duration_ms = 0;
        self.wall_duration_ms = 0;
        self.active_started_at_ms = self.clock_ms();
        self.active_sequence_count = 0;
        self.latest_context_sequence = 0;
        self.latest_context_used = null;
        self.total_cost = 0;
        self.input_tokens = 0;
        self.output_tokens = 0;
        self.cache_read_tokens = 0;
        self.cache_write_tokens = 0;
        self.cache_coverage = .{};
        self.cache_turn_id = null;
        self.turn_cache_coverage = .{};
        self.reasoning_tokens = 0;
        self.request_count = 0;
        self.billable_web_search_calls = 0;
        self.cost_estimated = false;
        self.origins = .initFill(.{});
        self.lines_added = 0;
        self.lines_removed = 0;
        self.incident_count = 0;
        self.dirty = false;
    }

    pub fn reserveInvocation(self: *Usage, feature_origin: FeatureOrigin) !u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.active_started_at_ms == 0) {
            self.active_started_at_ms = self.clock_ms();
        }
        const sequence = self.next_sequence;
        if (self.active_sequence_count == max_active_invocations) {
            telemetry.log(.err, "session", .{}, "usage invocation reservation failed reason=active_capacity limit={d}", .{max_active_invocations});
            return error.UsageCapacityExceeded;
        }
        const next_sequence = std.math.add(u64, sequence, 1) catch {
            telemetry.log(.err, "session", .{}, "usage invocation reservation failed reason=sequence_overflow sequence={d}", .{sequence});
            return error.UsageSequenceOverflow;
        };
        self.next_sequence = next_sequence;
        self.active_sequences[self.active_sequence_count] = .{ .sequence = sequence, .feature_origin = feature_origin };
        self.origins.getPtr(feature_origin).invocation_count += 1;
        self.active_sequence_count += 1;
        self.markDirtyUnlocked();
        return sequence;
    }

    pub fn configureCheckpointSink(self: *Usage, sink: ?UsageCheckpointSink) void {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        defer self.checkpoint_mutex.unlock(io_mod.getIo());
        self.checkpoint_sink = sink;
    }

    /// Replaces one fresh root ledger's contribution, not the session ledger.
    /// The root serializes calls through its checkpoint sink. Canonical writes
    /// are serialized here, before the caller persists its attributed stream.
    /// Resume restores the saved aggregate as the new baseline; historical root
    /// checkpoints must not be replayed, and new roots use fresh TurnIds.
    pub fn mergeRootCheckpoint(self: *Usage, alloc: Allocator, turn_id: u64, source: Snapshot) !void {
        if (turn_id == 0) return error.InvalidUsageRootTurn;
        try validateSnapshot(source);
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        defer self.checkpoint_mutex.unlock(io_mod.getIo());
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const entry = for (self.root_checkpoints.items) |*root| {
                if (root.turn_id == turn_id) break root;
            } else null;
            if (entry) |root| {
                if (!snapshotEql(root.snapshot, source)) {
                    const owned = try dupeSnapshotOwned(alloc, source);
                    root.snapshot.deinit(alloc);
                    root.snapshot = owned;
                    self.markDirtyUnlocked();
                }
            } else {
                var owned = try dupeSnapshotOwned(alloc, source);
                errdefer owned.deinit(alloc);
                try self.root_checkpoints.append(alloc, .{ .turn_id = turn_id, .snapshot = owned });
                self.markDirtyUnlocked();
            }
        }
        try self.persistCheckpointRequiredLocked();
    }

    /// Flushes through the configured sink without racing publication workers.
    pub fn persistCheckpointRequired(self: *Usage) !void {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        defer self.checkpoint_mutex.unlock(io_mod.getIo());
        try self.persistCheckpointRequiredLocked();
    }

    /// Session-wide settled provider totals, without copying recovery records.
    pub fn tokenTotals(self: *Usage) struct { input_tokens: u64, output_tokens: u64 } {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var input = self.input_tokens;
        var output = self.output_tokens;
        for (self.root_checkpoints.items) |root| {
            input +|= root.snapshot.input_tokens;
            output +|= root.snapshot.output_tokens;
        }
        return .{ .input_tokens = input, .output_tokens = output };
    }

    pub fn beginCacheTurn(self: *Usage, turn_id: u64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.cache_turn_id == turn_id) return;
        self.cache_turn_id = turn_id;
        self.turn_cache_coverage = .{};
    }

    /// Root ledgers are fresh per turn; canonical ledgers retain a resumed
    /// session baseline plus replaceable concurrent-root checkpoints.
    pub fn cacheRateSnapshot(self: *Usage, turn_id: ?u64) forecast_mod.CacheRate {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var session = self.cache_coverage;
        var turn: forecast_mod.CacheCoverage = .{};
        if (turn_id != null and self.cache_turn_id == turn_id) turn = self.turn_cache_coverage;
        for (self.root_checkpoints.items) |root| {
            session.merge(root.snapshot.cache_coverage);
            if (turn_id == root.turn_id) turn = root.snapshot.cache_coverage;
        }
        return .{ .turn_bp = turn.rate(), .session_bp = session.rate() };
    }

    fn observeCacheUsage(self: *Usage, sequence: u64, provider_usage: types.Usage) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.active_sequences[0..self.active_sequence_count]) |*active| {
            if (active.sequence != sequence or active.cache_observed) continue;
            active.cache_observed = true;
            self.cache_coverage.observe(provider_usage);
            self.turn_cache_coverage.observe(provider_usage);
            self.markDirtyUnlocked();
            return;
        }
    }

    pub fn configurePublicationSink(
        self: *Usage,
        sink: ?ProfilePublicationSink,
    ) void {
        self.publication_mutex.lockUncancelable(io_mod.getIo());
        self.publication_sink = sink;
        self.publication_mutex.unlock(io_mod.getIo());
        // Restored sessions can carry a backlog; publishing it waits on the
        // profile-wide ledger lock, so it must not run on the caller's thread.
        if (sink != null) self.scheduleProfilePublicationDrain();
    }

    pub fn persistCheckpoint(self: *Usage) bool {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        defer self.checkpoint_mutex.unlock(io_mod.getIo());
        return self.persistCheckpointBestEffortLocked();
    }

    fn reserveInvocationDurably(self: *Usage, feature_origin: FeatureOrigin) !u64 {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        defer self.checkpoint_mutex.unlock(io_mod.getIo());
        const sequence = try self.reserveInvocation(feature_origin);
        self.persistCheckpointRequiredLocked() catch |err| {
            self.finishInvocation(sequence, 0, .unbilled);
            return err;
        };
        return sequence;
    }

    fn finishInvocationDurably(
        self: *Usage,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
    ) !void {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.checkpoint_mutex.unlock(io_mod.getIo());
        self.finishInvocation(sequence, duration_ms, outcome);
        _ = try self.persistCheckpointForContinuationLocked();
        self.checkpoint_mutex.unlock(io_mod.getIo());
        self.scheduleProfilePublicationDrain();
    }

    fn finishObservedInvocationDurably(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        id: []const u8,
        origin: []const u8,
        team: ?[]const u8,
    ) !bool {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.checkpoint_mutex.unlock(io_mod.getIo());
        const accepted = self.finishObservedInvocationAccepted(
            alloc,
            sequence,
            duration_ms,
            outcome,
            id,
            origin,
            team,
        ) catch |err| {
            self.markBillingIncomplete();
            _ = try self.persistCheckpointForContinuationLocked();
            telemetry.log(.warn, "session", .{}, "usage generation checkpointed incomplete reason={s}", .{@errorName(err)});
            self.checkpoint_mutex.unlock(io_mod.getIo());
            self.scheduleProfilePublicationDrain();
            return false;
        };
        _ = try self.persistCheckpointForContinuationLocked();
        self.checkpoint_mutex.unlock(io_mod.getIo());
        return accepted;
    }

    fn finishDeferredInvocationDurably(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        reference: stream_provider.DeferredUsageReference,
    ) !bool {
        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.checkpoint_mutex.unlock(io_mod.getIo());
        const accepted = self.finishDeferredInvocationAccepted(
            alloc,
            sequence,
            duration_ms,
            outcome,
            reference,
        ) catch |err| {
            self.markBillingIncomplete();
            _ = try self.persistCheckpointForContinuationLocked();
            telemetry.log(.warn, "session", .{}, "usage generation checkpointed incomplete reason={s}", .{@errorName(err)});
            self.checkpoint_mutex.unlock(io_mod.getIo());
            self.scheduleProfilePublicationDrain();
            return false;
        };
        _ = try self.persistCheckpointForContinuationLocked();
        self.checkpoint_mutex.unlock(io_mod.getIo());
        return accepted;
    }

    fn finishExactInvocationDurably(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        provider: model_provider.ProviderId,
        external_id: []const u8,
        billing: types.ProviderBilling,
    ) !bool {
        var canonical_buffer: [30]u8 = undefined;
        const canonical_id = canonicalExactGenerationId(
            provider,
            external_id,
            &canonical_buffer,
        ) catch |err| {
            try self.finishInvocationDurably(
                sequence,
                duration_ms,
                if (outcome == .ambiguous_delivery)
                    .ambiguous_delivery
                else
                    .possibly_billed_without_identity,
            );
            telemetry.log(.warn, "session", .{}, "usage exact generation rejected reason={s}", .{@errorName(err)});
            return false;
        };
        const record = GenerationRecord{
            .id = canonical_id,
            .created_at_ms = billing.created_at_ms,
            .model = billing.model,
            .total_cost = billing.total_cost,
            .input_tokens = billing.input_tokens,
            .output_tokens = billing.output_tokens,
            .cache_read_tokens = billing.cache_read_tokens,
            .cache_write_tokens = billing.cache_write_tokens,
            .reasoning_tokens = billing.reasoning_tokens,
            .billable_web_search_calls = billing.billable_web_search_calls,
            .estimated = billing.estimated,
        };
        validateGenerationRecord(record) catch |err| {
            try self.finishInvocationDurably(
                sequence,
                duration_ms,
                if (outcome == .ambiguous_delivery)
                    .ambiguous_delivery
                else
                    .possibly_billed_without_identity,
            );
            telemetry.log(.warn, "session", .{}, "usage exact generation rejected reason={s}", .{@errorName(err)});
            return false;
        };

        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.checkpoint_mutex.unlock(io_mod.getIo());
        const durable_bridge = self.checkpoint_sink != null;
        const accepted = self.finishExactInvocationAccepted(
            alloc,
            sequence,
            duration_ms,
            outcome,
            provider,
            canonical_id,
            record,
            durable_bridge,
        ) catch |err| {
            self.markBillingIncomplete();
            _ = try self.persistCheckpointForContinuationLocked();
            self.checkpoint_mutex.unlock(io_mod.getIo());
            telemetry.log(.warn, "session", .{}, "usage exact generation checkpointed incomplete reason={s}", .{@errorName(err)});
            return false;
        };
        if (!accepted) {
            _ = try self.persistCheckpointForContinuationLocked();
            self.checkpoint_mutex.unlock(io_mod.getIo());
            return false;
        }
        if (durable_bridge and !(try self.persistCheckpointForContinuationLocked())) {
            self.checkpoint_mutex.unlock(io_mod.getIo());
            return false;
        }
        self.checkpoint_mutex.unlock(io_mod.getIo());
        if (durable_bridge) self.scheduleProfilePublicationDrain();
        return true;
    }

    fn finishExactInvocationAccepted(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        provider: model_provider.ProviderId,
        generation_id: []const u8,
        record: GenerationRecord,
        durable_bridge: bool,
    ) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const feature_origin = self.finishInvocationUnlocked(sequence, duration_ms, outcome) orelse return false;
        errdefer if (feature_origin != .general) self.recordIncidentUnlocked(.incomplete, self.clock_ms(), feature_origin);
        try self.observeGenerationFieldsUnlocked(
            alloc,
            sequence,
            generation_id,
            provider,
            exact_usage_origin,
            null,
            null,
            null,
            null,
            feature_origin,
        );
        if (durable_bridge) {
            try self.stagePublicationBacklogUnlocked(
                alloc,
                generationFactBorrowed(record, feature_origin),
            );
        } else {
            try self.applyGenerationUnlocked(alloc, record, false);
        }
        return true;
    }

    fn persistCheckpointRequiredLocked(self: *Usage) !void {
        const sink = self.checkpoint_sink orelse return;
        var persisted = try self.snapshotCurrent(sink.allocator);
        defer persisted.deinit(sink.allocator);
        try sink.persist(sink.context, persisted);
        self.markClean(persisted);
    }

    fn persistCheckpointBestEffortLocked(self: *Usage) bool {
        return self.persistCheckpointForContinuationLocked() catch |err| {
            telemetry.log(.err, "session", .{}, "usage checkpoint continuation failed err={s}", .{@errorName(err)});
            return false;
        };
    }

    fn persistCheckpointForContinuationLocked(self: *Usage) error{ SessionPersistenceUncertain, SessionWriterChanged, SessionWriterParked, SessionCommitFailed }!bool {
        const sink = self.checkpoint_sink orelse return true;
        var persisted = self.snapshotCurrent(sink.allocator) catch |err| {
            self.markBillingIncomplete();
            telemetry.log(.warn, "session", .{}, "usage checkpoint unavailable; billing marked incomplete reason={s}", .{@errorName(err)});
            return false;
        };
        defer persisted.deinit(sink.allocator);
        sink.persist(sink.context, persisted) catch |err| {
            self.markBillingIncomplete();
            telemetry.log(.warn, "session", .{}, "usage checkpoint unavailable; billing marked incomplete reason={s}", .{@errorName(err)});
            switch (err) {
                error.SessionPersistenceUncertain,
                error.SessionWriterChanged,
                error.SessionWriterParked,
                error.SessionCommitFailed,
                => return @errorCast(err),
                else => {},
            }
            return false;
        };
        self.markClean(persisted);
        return true;
    }

    pub fn finishInvocation(
        self: *Usage,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
    ) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = self.finishInvocationUnlocked(sequence, duration_ms, outcome);
    }

    pub fn finishObservedInvocation(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        id: []const u8,
        origin: []const u8,
        team: ?[]const u8,
    ) !void {
        _ = try self.finishObservedInvocationAccepted(
            alloc,
            sequence,
            duration_ms,
            outcome,
            id,
            origin,
            team,
        );
    }

    fn finishObservedInvocationAccepted(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        id: []const u8,
        origin: []const u8,
        team: ?[]const u8,
    ) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const feature_origin = self.finishInvocationUnlocked(sequence, duration_ms, outcome) orelse return false;
        errdefer if (feature_origin != .general) self.recordIncidentUnlocked(.incomplete, self.clock_ms(), feature_origin);
        try validateGenerationId(id);
        try validateOrigin(origin);
        if (team) |value| try validateTeam(value);
        self.observeGenerationUnlocked(alloc, sequence, id, origin, team, feature_origin) catch |err| {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return err;
        };
        return true;
    }

    fn finishDeferredInvocationAccepted(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
        reference: stream_provider.DeferredUsageReference,
    ) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const feature_origin = self.finishInvocationUnlocked(sequence, duration_ms, outcome) orelse return false;
        errdefer if (feature_origin != .general) self.recordIncidentUnlocked(.incomplete, self.clock_ms(), feature_origin);
        try validateGenerationId(reference.generation_id);
        try validateOrigin(reference.scope);
        if (reference.tenant) |value| try validateTeam(value);
        if (reference.account_id) |value| try validateIdentifier(value);
        self.observeGenerationAuthorityUnlocked(alloc, sequence, reference, feature_origin) catch |err| {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return err;
        };
        return true;
    }

    fn finishInvocationUnlocked(
        self: *Usage,
        sequence: u64,
        duration_ms: u64,
        outcome: DeliveryOutcome,
    ) ?FeatureOrigin {
        if (sequence == 0 or sequence >= self.next_sequence) {
            self.billing = .incomplete;
            self.api_duration_complete = false;
            self.markDirtyUnlocked();
            return null;
        }
        const active_index = for (self.active_sequences[0..self.active_sequence_count], 0..) |active, index| {
            if (active.sequence == sequence) break index;
        } else return null;
        const feature_origin = self.active_sequences[active_index].feature_origin;
        self.active_sequence_count -= 1;
        self.active_sequences[active_index] = self.active_sequences[self.active_sequence_count];
        self.api_duration_ms = std.math.add(u64, self.api_duration_ms, duration_ms) catch |err| {
            telemetry.log(.warn, "session", .{}, "usage API duration accumulation failed err={s}", .{@errorName(err)});
            self.billing = .incomplete;
            self.api_duration_complete = false;
            self.markDirtyUnlocked();
            return null;
        };
        switch (outcome) {
            .unbilled => self.origins.getPtr(feature_origin).unbilled_count += 1,
            .observed_generation => {},
            .possibly_billed_without_identity, .ambiguous_delivery => {
                self.billing = .incomplete;
                self.origins.getPtr(feature_origin).incomplete = true;
                self.recordIncidentUnlocked(.incomplete, self.clock_ms(), feature_origin);
            },
        }
        if (self.active_sequence_count == 0) {
            self.settled_through_sequence = self.next_sequence - 1;
        }
        self.markDirtyUnlocked();
        return feature_origin;
    }

    fn observeGenerationUnlocked(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        id: []const u8,
        origin: []const u8,
        team: ?[]const u8,
        feature_origin: FeatureOrigin,
    ) !void {
        return self.observeGenerationFieldsUnlocked(
            alloc,
            sequence,
            id,
            .unselected,
            origin,
            team,
            null,
            null,
            null,
            feature_origin,
        );
    }

    fn observeGenerationAuthorityUnlocked(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        reference: stream_provider.DeferredUsageReference,
        feature_origin: FeatureOrigin,
    ) !void {
        return self.observeGenerationFieldsUnlocked(
            alloc,
            sequence,
            reference.generation_id,
            reference.provider,
            reference.scope,
            reference.tenant,
            reference.credential_source,
            reference.credential_identity,
            reference.account_id,
            feature_origin,
        );
    }

    fn observeGenerationFieldsUnlocked(
        self: *Usage,
        alloc: Allocator,
        sequence: u64,
        id: []const u8,
        provider: model_provider.ProviderId,
        origin: []const u8,
        team: ?[]const u8,
        credential_source: ?types.CredentialSource,
        credential_identity: ?credential_authority.Identity,
        account_id: ?[]const u8,
        feature_origin: FeatureOrigin,
    ) !void {
        for (self.pending.items) |pending| {
            if (pending.sequence == sequence and !std.mem.eql(u8, pending.id, id)) {
                self.billing = .incomplete;
                self.markDirtyUnlocked();
                return error.ConflictingGenerationIdentity;
            }
            if (std.mem.eql(u8, pending.id, id)) {
                if (pending.sequence != sequence or
                    pending.feature_origin != feature_origin or
                    !pending.provider.same_authority(provider) or
                    !std.mem.eql(u8, pending.origin, origin) or
                    !mem_utils.optionalEql(pending.team, team) or
                    pending.credential_source != credential_source or
                    !optionalCredentialIdentitiesEqual(pending.credential_identity, credential_identity) or
                    !mem_utils.optionalEql(pending.account_id, account_id))
                {
                    self.billing = .incomplete;
                    self.markDirtyUnlocked();
                    return error.ConflictingGenerationIdentity;
                }
                return;
            }
        }
        if (self.pending.items.len >= max_pending_generations) {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return error.UsageCapacityExceeded;
        }
        var added_identifier_bytes = id.len + origin.len;
        if (team) |value| added_identifier_bytes += value.len;
        if (account_id) |value| added_identifier_bytes += value.len;
        const next_identifier_bytes = self.identifierBytesUnlocked() + added_identifier_bytes;
        if (next_identifier_bytes > max_identifier_bytes) {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return error.UsageCapacityExceeded;
        }
        const owned_id = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, owned_id);
        const owned_origin = try mem_utils.dupe(alloc, origin);
        errdefer mem_utils.free(alloc, owned_origin);
        const owned_team = if (team) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (owned_team) |value| mem_utils.free(alloc, value);
        const owned_account_id = if (account_id) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (owned_account_id) |value| mem_utils.free(alloc, value);
        try self.pending.append(alloc, .{
            .id = owned_id,
            .sequence = sequence,
            .provider = provider,
            .origin = owned_origin,
            .team = owned_team,
            .credential_source = credential_source,
            .credential_identity = credential_identity,
            .account_id = owned_account_id,
            .observed_at_ms = self.clock_ms(),
            .feature_origin = feature_origin,
        });
        if (self.billing == .complete) self.billing = .pending;
        self.markDirtyUnlocked();
    }

    pub fn applyGeneration(self: *Usage, alloc: Allocator, feature_origin: FeatureOrigin, record: GenerationRecord) !void {
        try validateGenerationRecord(record);

        self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
        const fact = generationFactBorrowed(record, feature_origin);
        const publication = self.publishFact(fact);
        if (publication != .durable and self.checkpoint_sink != null) {
            self.stagePublicationBacklog(alloc, fact) catch |err| {
                self.checkpoint_mutex.unlock(io_mod.getIo());
                self.flushProfilePublications();
                return err;
            };
            if (!self.persistCheckpointBestEffortLocked()) {
                self.checkpoint_mutex.unlock(io_mod.getIo());
                self.flushProfilePublications();
                return error.ProfilePublicationRecoveryUnavailable;
            }
            self.checkpoint_mutex.unlock(io_mod.getIo());
            self.flushProfilePublications();
            // The rollback-readable event omits the richer publication fact,
            // so the pending generation remains the canonical recovery bridge
            // even when the sidecar preserves the full backlog.
            return;
        }
        if (publication == .failed) {
            self.stagePublicationBacklog(alloc, fact) catch |err| {
                self.checkpoint_mutex.unlock(io_mod.getIo());
                self.flushProfilePublications();
                return err;
            };
        }

        self.mutex.lockUncancelable(io_mod.getIo());
        self.applyGenerationUnlocked(
            alloc,
            record,
            publication == .durable,
        ) catch |err| {
            self.mutex.unlock(io_mod.getIo());
            self.checkpoint_mutex.unlock(io_mod.getIo());
            self.flushProfilePublications();
            return err;
        };
        self.mutex.unlock(io_mod.getIo());
        _ = self.persistCheckpointBestEffortLocked();
        self.checkpoint_mutex.unlock(io_mod.getIo());
        if (publication == .failed) self.flushProfilePublications();
    }

    fn applyGenerationUnlocked(
        self: *Usage,
        alloc: Allocator,
        record: GenerationRecord,
        published: bool,
    ) !void {
        const pending_index = for (self.pending.items, 0..) |pending, index| {
            if (std.mem.eql(u8, pending.id, record.id)) break index;
        } else {
            if (published) self.removePublicationBacklogUnlocked(alloc, record.id);
            return;
        };
        const pending_sequence = self.pending.items[pending_index].sequence;

        const model_index = for (self.models.items, 0..) |model, index| {
            if (std.mem.eql(u8, model.model, record.model)) break index;
        } else null;
        if (model_index == null and self.models.items.len >= max_models) {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return error.UsageCapacityExceeded;
        }
        if (model_index == null) {
            const resolved_pending = self.pending.items[pending_index];
            var removed_identifier_bytes = resolved_pending.id.len +
                resolved_pending.origin.len;
            if (resolved_pending.team) |team| removed_identifier_bytes += team.len;
            if (resolved_pending.account_id) |account_id| removed_identifier_bytes += account_id.len;
            const next_identifier_bytes = self.identifierBytesUnlocked() - removed_identifier_bytes + record.model.len;
            if (next_identifier_bytes > max_identifier_bytes) {
                self.billing = .incomplete;
                self.markDirtyUnlocked();
                return error.UsageCapacityExceeded;
            }
        }

        const next_total_cost = if (record.total_cost) |cost| self.total_cost + cost else self.total_cost;
        if (!std.math.isFinite(next_total_cost)) {
            self.billing = .incomplete;
            self.markDirtyUnlocked();
            return error.UsageOverflow;
        }
        const next_input_tokens = std.math.add(u64, self.input_tokens, record.input_tokens) catch return self.failOverflow();
        const next_output_tokens = std.math.add(u64, self.output_tokens, record.output_tokens) catch return self.failOverflow();
        const next_cache_read_tokens = std.math.add(u64, self.cache_read_tokens, record.cache_read_tokens) catch return self.failOverflow();
        const next_cache_write_tokens = std.math.add(u64, self.cache_write_tokens, record.cache_write_tokens) catch return self.failOverflow();
        const next_reasoning_tokens = try addOptionalCounter(
            self.reasoning_tokens,
            record.reasoning_tokens,
        );
        const next_request_count = if (self.request_count) |requests|
            std.math.add(u64, requests, 1) catch return self.failOverflow()
        else
            null;
        const next_web_search_calls = std.math.add(
            u64,
            self.billable_web_search_calls,
            record.billable_web_search_calls,
        ) catch return self.failOverflow();
        const feature_origin = self.pending.items[pending_index].feature_origin;
        var next_origin = self.origins.get(feature_origin);
        try next_origin.addFact(generationFactBorrowed(record, feature_origin));

        var owned_model: ?[]u8 = null;
        errdefer if (owned_model) |model| mem_utils.free(alloc, model);
        if (model_index == null) {
            owned_model = try mem_utils.dupe(alloc, record.model);
            try self.models.ensureUnusedCapacity(alloc, 1);
        }

        if (model_index) |index| {
            try addRecordToModel(&self.models.items[index], record, pending_sequence);
        } else {
            var model = ModelAggregate{
                .model = owned_model.?,
                .first_sequence = pending_sequence,
                .reasoning_tokens = 0,
                .request_count = 0,
            };
            owned_model = null;
            try addRecordToModel(&model, record, pending_sequence);
            self.models.appendAssumeCapacity(model);
        }
        self.sortModelsBySequenceUnlocked();

        self.total_cost = next_total_cost;
        self.input_tokens = next_input_tokens;
        self.output_tokens = next_output_tokens;
        self.cache_read_tokens = next_cache_read_tokens;
        self.cache_write_tokens = next_cache_write_tokens;
        self.reasoning_tokens = next_reasoning_tokens;
        self.request_count = next_request_count;
        self.billable_web_search_calls = next_web_search_calls;
        self.cost_estimated = self.cost_estimated or record.estimated;
        self.origins.set(feature_origin, next_origin);
        if (record.total_cost == null) self.billing = .incomplete;

        var removed = self.pending.orderedRemove(pending_index);
        removed.deinit(alloc);
        if (published) self.removePublicationBacklogUnlocked(alloc, record.id);
        if (self.billing == .pending and self.pending.items.len == 0) {
            self.billing = .complete;
        }
        self.markDirtyUnlocked();
    }

    const PublicationResult = enum {
        not_configured,
        durable,
        failed,
    };

    fn publishFact(
        self: *Usage,
        fact: usage_report.GenerationFact,
    ) PublicationResult {
        self.publication_mutex.lockUncancelable(io_mod.getIo());
        defer self.publication_mutex.unlock(io_mod.getIo());
        const sink = self.publication_sink orelse return .not_configured;
        sink.publish(sink.context, .{ .generation = fact }) catch |err| {
            telemetry.log(.err, "session", .{}, "usage profile publication failed id={s} reason={s}", .{ fact.id, @errorName(err) });
            return .failed;
        };
        return .durable;
    }

    fn stagePublicationBacklog(
        self: *Usage,
        alloc: Allocator,
        fact: usage_report.GenerationFact,
    ) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.stagePublicationBacklogUnlocked(alloc, fact);
    }

    fn stagePublicationBacklogUnlocked(
        self: *Usage,
        alloc: Allocator,
        fact: usage_report.GenerationFact,
    ) !void {
        const pending_exists = for (self.pending.items) |pending| {
            if (std.mem.eql(u8, pending.id, fact.id)) break true;
        } else false;
        if (!pending_exists) return;
        for (self.publication_backlog.items) |existing| {
            if (!std.mem.eql(u8, existing.id, fact.id)) continue;
            if (!usage_report.GenerationFact.eql(existing, fact)) {
                self.billing = .incomplete;
                self.recordIncidentUnlocked(.incomplete, fact.created_at_ms, fact.feature_origin);
                self.markDirtyUnlocked();
                return error.ConflictingGenerationRecord;
            }
            return;
        }
        if (self.publication_backlog.items.len == max_publication_backlog) {
            self.billing = .incomplete;
            self.recordIncidentUnlocked(.incomplete, fact.created_at_ms, fact.feature_origin);
            self.markDirtyUnlocked();
            return error.UsageCapacityExceeded;
        }
        var owned = try fact.dupe(alloc);
        errdefer owned.deinit(alloc);
        try self.publication_backlog.append(alloc, owned);
        self.markDirtyUnlocked();
    }

    fn snapshotProfilePublications(
        self: *Usage,
        alloc: Allocator,
    ) !ProfilePublicationBatch {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());

        const observed_at_ms = @max(self.clock_ms(), 0);
        var checkpoint_changed = false;
        for (self.pending.items) |*pending| {
            if (pending.observed_at_ms != null) continue;
            pending.observed_at_ms = observed_at_ms;
            self.markDirtyUnlocked();
            checkpoint_changed = true;
        }

        const pending = try alloc.alloc(
            usage_report.PendingMarker,
            self.pending.items.len,
        );
        errdefer mem_utils.free(alloc, pending);
        var copied_pending: usize = 0;
        errdefer for (pending[0..copied_pending]) |*marker| marker.deinit(alloc);
        for (self.pending.items, 0..) |generation, index| {
            pending[index] = .{
                .id = try mem_utils.dupe(alloc, generation.id),
                .observed_at_ms = generation.observed_at_ms.?,
                .feature_origin = generation.feature_origin,
            };
            copied_pending += 1;
        }

        const incidents = try alloc.dupe(
            usage_report.Incident,
            self.incidents[0..self.incident_count],
        );
        errdefer mem_utils.free(alloc, incidents);

        const facts = try alloc.alloc(
            usage_report.GenerationFact,
            self.publication_backlog.items.len,
        );
        errdefer mem_utils.free(alloc, facts);
        var copied_facts: usize = 0;
        errdefer for (facts[0..copied_facts]) |*fact| fact.deinit(alloc);
        for (self.publication_backlog.items, 0..) |fact, index| {
            facts[index] = try fact.dupe(alloc);
            copied_facts += 1;
        }

        return .{
            .pending = pending,
            .incidents = incidents,
            .facts = facts,
            .checkpoint_changed = checkpoint_changed,
        };
    }

    /// Queues a profile-publication drain so invocation finish paths never run
    /// the append-only store's full-file parse on the agent worker thread. The
    /// session checkpoint is already durable before this is called; the drain
    /// only updates the profile-level usage ledger. Tests keep the legacy
    /// synchronous flush so assertions stay deterministic.
    fn scheduleProfilePublicationDrain(self: *Usage) void {
        if (builtin.is_test or comptime builtin.os.tag == .wasi) {
            self.flushProfilePublications();
            return;
        }
        _ = self.publication_drain_epoch.fetchAdd(1, .seq_cst);
        self.publication_drain_mutex.lockUncancelable(io_mod.getIo());
        defer self.publication_drain_mutex.unlock(io_mod.getIo());
        if (self.publication_drain_thread) |thread| {
            if (!self.publication_drain_done.load(.seq_cst)) return;
            thread.join();
            self.publication_drain_thread = null;
            self.publication_drain_done.store(true, .seq_cst);
        }
        self.publication_mutex.lockUncancelable(io_mod.getIo());
        const has_sink = self.publication_sink != null;
        self.publication_mutex.unlock(io_mod.getIo());
        if (!has_sink) return;
        self.publication_drain_cancel.store(false, .seq_cst);
        self.publication_drain_done.store(false, .seq_cst);
        self.publication_drain_thread = io_mod.spawnThread(.{}, publicationDrainThreadMain, .{self}) catch |err| {
            self.publication_drain_done.store(true, .seq_cst);
            telemetry.log(.err, "session", .{}, "usage profile publication drain start failed reason={s}", .{@errorName(err)});
            self.flushProfilePublications();
            return;
        };
    }

    /// Stops the background profile-publication drain, joining any live worker.
    /// A later schedule starts a fresh worker.
    fn stopPublicationDrain(self: *Usage) void {
        if (builtin.is_test or comptime builtin.os.tag == .wasi) return;
        self.publication_drain_cancel.store(true, .seq_cst);
        self.publication_drain_mutex.lockUncancelable(io_mod.getIo());
        defer self.publication_drain_mutex.unlock(io_mod.getIo());
        const thread = self.publication_drain_thread;
        self.publication_drain_thread = null;
        if (thread) |handle| handle.join();
        self.publication_drain_done.store(true, .seq_cst);
        self.publication_drain_cancel.store(false, .seq_cst);
    }

    fn flushProfilePublications(self: *Usage) void {
        self.publication_mutex.lockUncancelable(io_mod.getIo());
        const sink = self.publication_sink orelse {
            self.publication_mutex.unlock(io_mod.getIo());
            return;
        };

        var batch = self.snapshotProfilePublications(sink.allocator) catch |err| {
            self.publication_mutex.unlock(io_mod.getIo());
            telemetry.log(.err, "session", .{}, "usage profile publication copy failed reason={s}", .{@errorName(err)});
            return;
        };
        defer batch.deinit(sink.allocator);

        var published_any = false;
        // An unavailable ledger lock blocks every remaining item the same way.
        // Unpublished items stay queued in session state for the next flush.
        publish: {
            for (batch.pending) |marker| {
                sink.publish(sink.context, .{ .pending = marker }) catch |err| {
                    telemetry.log(.err, "session", .{}, "usage profile pending publication failed id={s} reason={s}", .{ marker.id, @errorName(err) });
                    if (ledgerLockUnavailable(err)) break :publish;
                };
            }
            for (batch.incidents) |incident| {
                sink.publish(sink.context, .{ .incident = incident }) catch |err| {
                    telemetry.log(.err, "session", .{}, "usage profile incident publication failed reason={s}", .{@errorName(err)});
                    if (ledgerLockUnavailable(err)) break :publish;
                    continue;
                };
                self.mutex.lockUncancelable(io_mod.getIo());
                self.removeIncidentUnlocked(incident);
                self.mutex.unlock(io_mod.getIo());
                published_any = true;
            }

            for (batch.facts) |fact| {
                sink.publish(sink.context, .{ .generation = fact }) catch |err| {
                    telemetry.log(.err, "session", .{}, "usage profile backlog retry failed id={s} reason={s}", .{ fact.id, @errorName(err) });
                    if (ledgerLockUnavailable(err)) break :publish;
                    continue;
                };
                self.mutex.lockUncancelable(io_mod.getIo());
                self.applyGenerationUnlocked(
                    sink.allocator,
                    generationRecordBorrowed(fact),
                    true,
                ) catch |err| {
                    self.billing = .incomplete;
                    self.recordIncidentUnlocked(.incomplete, fact.created_at_ms, fact.feature_origin);
                    self.removePublicationBacklogUnlocked(sink.allocator, fact.id);
                    self.markDirtyUnlocked();
                    telemetry.log(.err, "session", .{}, "usage profile backlog settlement failed id={s} reason={s}", .{ fact.id, @errorName(err) });
                };
                self.mutex.unlock(io_mod.getIo());
                published_any = true;
            }
        }
        self.publication_mutex.unlock(io_mod.getIo());

        if (batch.checkpoint_changed or published_any) {
            self.checkpoint_mutex.lockUncancelable(io_mod.getIo());
            _ = self.persistCheckpointBestEffortLocked();
            self.checkpoint_mutex.unlock(io_mod.getIo());
        }
    }

    /// Another process holds the profile ledger lock, or this process stopped
    /// waiting for it because it is exiting.
    fn ledgerLockUnavailable(err: anyerror) bool {
        return err == error.UsageLockBusy or err == error.UsageLockAbandoned;
    }

    fn removePublicationBacklogUnlocked(
        self: *Usage,
        alloc: Allocator,
        id: []const u8,
    ) void {
        const index = for (self.publication_backlog.items, 0..) |fact, fact_index| {
            if (std.mem.eql(u8, fact.id, id)) break fact_index;
        } else return;
        var removed = self.publication_backlog.orderedRemove(index);
        removed.deinit(alloc);
        self.markDirtyUnlocked();
    }

    fn removeIncidentUnlocked(
        self: *Usage,
        incident: usage_report.Incident,
    ) void {
        const index = for (self.incidents[0..self.incident_count], 0..) |existing, incident_index| {
            if (existing.occurred_at_ms == incident.occurred_at_ms and
                existing.completeness == incident.completeness and
                existing.feature_origin == incident.feature_origin)
            {
                break incident_index;
            }
        } else return;
        std.mem.copyForwards(
            usage_report.Incident,
            self.incidents[index .. self.incident_count - 1],
            self.incidents[index + 1 .. self.incident_count],
        );
        self.incident_count -= 1;
        self.markDirtyUnlocked();
    }

    fn recordIncidentUnlocked(
        self: *Usage,
        completeness: usage_report.Completeness,
        occurred_at_ms: i64,
        feature_origin: FeatureOrigin,
    ) void {
        if (occurred_at_ms < 0) return;
        for (self.incidents[0..self.incident_count]) |incident| {
            if (incident.occurred_at_ms == occurred_at_ms and
                incident.completeness == completeness and incident.feature_origin == feature_origin)
            {
                return;
            }
        }
        if (self.incident_count == max_usage_incidents) {
            var newest_at_ms = occurred_at_ms;
            var origins = std.EnumSet(FeatureOrigin).initOne(feature_origin);
            for (self.incidents[0..self.incident_count]) |incident| {
                newest_at_ms = @max(newest_at_ms, incident.occurred_at_ms);
                origins.insert(incident.feature_origin);
            }
            self.incident_count = 0;
            for (std.enums.values(FeatureOrigin)) |origin| {
                if (!origins.contains(origin)) continue;
                self.incidents[self.incident_count] = .{
                    .occurred_at_ms = newest_at_ms,
                    .completeness = .incomplete,
                    .feature_origin = origin,
                };
                self.incident_count += 1;
            }
            return;
        }
        self.incidents[self.incident_count] = .{
            .occurred_at_ms = occurred_at_ms,
            .completeness = completeness,
            .feature_origin = feature_origin,
        };
        self.incident_count += 1;
    }

    fn sortModelsBySequenceUnlocked(self: *Usage) void {
        var index: usize = 1;
        while (index < self.models.items.len) : (index += 1) {
            var current = index;
            while (current > 0 and
                self.models.items[current - 1].first_sequence >
                    self.models.items[current].first_sequence)
            {
                std.mem.swap(
                    ModelAggregate,
                    &self.models.items[current - 1],
                    &self.models.items[current],
                );
                current -= 1;
            }
        }
    }

    pub fn recordCommittedLines(self: *Usage, additions: usize, deletions: usize) !void {
        const additions_u64 = std.math.cast(u64, additions) orelse return error.UsageOverflow;
        const deletions_u64 = std.math.cast(u64, deletions) orelse return error.UsageOverflow;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.lines_added = std.math.add(u64, self.lines_added, additions_u64) catch {
            self.code_complete = false;
            self.markDirtyUnlocked();
            return error.UsageOverflow;
        };
        self.lines_removed = std.math.add(u64, self.lines_removed, deletions_u64) catch {
            self.code_complete = false;
            self.markDirtyUnlocked();
            return error.UsageOverflow;
        };
        self.markDirtyUnlocked();
    }

    /// Copies one feature's usage while background workers share this ledger.
    pub fn originUsage(self: *Usage, origin: FeatureOrigin) usage_report.OriginUsage {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var result = self.origins.get(origin);
        for (self.root_checkpoints.items) |root| {
            result.merge(root.snapshot.origins.get(origin)) catch |err| {
                telemetry.log(.warn, "session", .{}, "usage origin aggregation failed err={s}", .{@errorName(err)});
                result.incomplete = true;
            };
        }
        return result;
    }

    /// Model invocations reserved and not yet finished; nonzero while the
    /// ledger's owner is talking to a model.
    pub fn activeInvocationCount(self: *Usage) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.active_sequence_count;
    }

    pub const LiveContextSnapshot = struct {
        used: u64,
        complete_cost: ?f64,
    };

    /// Returns the latest provider-reported context usage. This state is
    /// intentionally runtime-only: a restored billing aggregate cannot prove
    /// how much context the next model request currently occupies.
    pub fn liveContextSnapshot(self: *Usage) ?LiveContextSnapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return .{
            .used = self.latest_context_used orelse return null,
            .complete_cost = if (self.billing == .complete)
                self.total_cost
            else
                null,
        };
    }

    fn observeContextUsage(self: *Usage, sequence: u64, provider_usage: types.Usage) void {
        const used: ?u64 = if (provider_usage.input_tokens) |input|
            if (provider_usage.output_tokens) |output|
                std.math.add(u64, input, output) catch null
            else
                null
        else
            null;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (sequence < self.latest_context_sequence) return;
        self.latest_context_sequence = sequence;
        self.latest_context_used = used;
    }

    /// Returns an owned point-in-time snapshot. The caller must call `deinit`.
    pub fn snapshot(self: *Usage, alloc: Allocator) !Snapshot {
        self.finishReconciliationIfDone();
        return self.snapshotCurrent(alloc);
    }

    fn snapshotCurrent(self: *Usage, alloc: Allocator) !Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());

        var result = try self.snapshotLocalUnlocked(alloc);
        errdefer result.deinit(alloc);
        for (self.root_checkpoints.items) |root| {
            try mergeRootSnapshotOwned(alloc, &result, root.snapshot);
        }
        return result;
    }

    fn snapshotLocal(self: *Usage, alloc: Allocator) !Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.snapshotLocalUnlocked(alloc);
    }

    fn snapshotLocalUnlocked(self: *Usage, alloc: Allocator) !Snapshot {
        const models = try alloc.alloc(ModelAggregate, self.models.items.len);
        errdefer mem_utils.free(alloc, models);
        var copied_models: usize = 0;
        errdefer for (models[0..copied_models]) |*model| model.deinit(alloc);
        for (self.models.items, 0..) |model, index| {
            models[index] = try model.dupe(alloc);
            copied_models += 1;
        }

        const pending = try alloc.alloc(PendingGeneration, self.pending.items.len);
        errdefer mem_utils.free(alloc, pending);
        var copied_pending: usize = 0;
        errdefer for (pending[0..copied_pending]) |*generation| generation.deinit(alloc);
        for (self.pending.items, 0..) |generation, index| {
            pending[index] = try generation.dupe(alloc);
            copied_pending += 1;
        }

        const publication_backlog = try alloc.alloc(
            usage_report.GenerationFact,
            self.publication_backlog.items.len,
        );
        errdefer mem_utils.free(alloc, publication_backlog);
        var copied_publications: usize = 0;
        errdefer for (publication_backlog[0..copied_publications]) |*fact| {
            fact.deinit(alloc);
        };
        for (self.publication_backlog.items, 0..) |fact, index| {
            publication_backlog[index] = try fact.dupe(alloc);
            copied_publications += 1;
        }

        const incidents = try alloc.dupe(
            usage_report.Incident,
            self.incidents[0..self.incident_count],
        );
        errdefer mem_utils.free(alloc, incidents);

        const now_ms = self.clock_ms();
        if (self.active_started_at_ms == 0) self.active_started_at_ms = now_ms;
        const active_elapsed_ms = if (now_ms > self.active_started_at_ms)
            @as(u64, @intCast(now_ms - self.active_started_at_ms))
        else
            0;
        const wall_duration_ms = std.math.add(
            u64,
            self.wall_duration_ms,
            active_elapsed_ms,
        ) catch std.math.maxInt(u64);
        return .{
            .billing = if (self.active_sequence_count > 0)
                .incomplete
            else
                self.billing,
            .api_duration_complete = self.api_duration_complete and
                self.active_sequence_count == 0,
            .wall_duration_complete = self.wall_duration_complete and
                wall_duration_ms != std.math.maxInt(u64),
            .code_complete = self.code_complete,
            .next_sequence = self.next_sequence,
            .settled_through_sequence = self.settled_through_sequence,
            .api_duration_ms = self.api_duration_ms,
            .wall_duration_ms = wall_duration_ms,
            .total_cost = self.total_cost,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_write_tokens = self.cache_write_tokens,
            .cache_coverage = self.cache_coverage,
            .reasoning_tokens = self.reasoning_tokens,
            .request_count = self.request_count,
            .billable_web_search_calls = self.billable_web_search_calls,
            .cost_estimated = self.cost_estimated,
            .lines_added = self.lines_added,
            .lines_removed = self.lines_removed,
            .models = models,
            .pending = pending,
            .publication_backlog = publication_backlog,
            .incidents = incidents,
            .origins = self.origins,
            .checkpoint_revision = self.checkpoint_revision,
        };
    }

    /// Returns the current session through the shared usage-report contract.
    pub fn reportSnapshot(
        self: *Usage,
        alloc: Allocator,
    ) !usage_report.Snapshot {
        return self.reportSnapshotIncluding(alloc, &.{});
    }

    /// Like `reportSnapshot`, with each child session's saved usage added to
    /// the totals, model rows, and API time. Children record their own
    /// provider calls, so nothing here is counted twice. Wall time stays the
    /// session's own because children run inside it.
    pub fn reportSnapshotIncluding(
        self: *Usage,
        alloc: Allocator,
        children: []const Snapshot,
    ) !usage_report.Snapshot {
        var source_snapshot = try self.snapshot(alloc);
        defer source_snapshot.deinit(alloc);

        var total = source_snapshot;
        var models: std.ArrayList(usage_report.SessionModelSource) = .empty;
        defer models.deinit(alloc);
        try addModelRows(alloc, &models, source_snapshot.models);
        for (children) |child| {
            total.billing = worseAvailability(total.billing, child.billing);
            total.api_duration_complete = total.api_duration_complete and child.api_duration_complete;
            total.code_complete = total.code_complete and child.code_complete;
            total.api_duration_ms +|= child.api_duration_ms;
            total.total_cost += child.total_cost;
            total.cost_estimated = total.cost_estimated or child.cost_estimated;
            total.input_tokens +|= child.input_tokens;
            total.output_tokens +|= child.output_tokens;
            total.cache_read_tokens +|= child.cache_read_tokens;
            total.cache_write_tokens +|= child.cache_write_tokens;
            total.reasoning_tokens = addOptional(total.reasoning_tokens, child.reasoning_tokens);
            total.request_count = addOptional(total.request_count, child.request_count);
            total.lines_added +|= child.lines_added;
            total.lines_removed +|= child.lines_removed;
            try addModelRows(alloc, &models, child.models);
            for (std.enums.values(FeatureOrigin)) |origin| {
                try total.origins.getPtr(origin).merge(child.origins.get(origin));
            }
        }

        const snapshot_time_ms = @max(self.clock_ms(), 0);
        const wall_duration_ms = std.math.cast(i64, total.wall_duration_ms) orelse
            snapshot_time_ms;
        return usage_report.buildSessionSnapshot(alloc, .{
            .snapshot_time_ms = snapshot_time_ms,
            .session_started_at_ms = @max(snapshot_time_ms -| wall_duration_ms, 0),
            .completeness = switch (total.billing) {
                .complete => .complete,
                .pending => .pending,
                .incomplete => .incomplete,
            },
            .total_cost = total.total_cost,
            .cost_estimated = total.cost_estimated,
            .input_tokens = total.input_tokens,
            .output_tokens = total.output_tokens,
            .cache_read_tokens = total.cache_read_tokens,
            .cache_write_tokens = total.cache_write_tokens,
            .reasoning_tokens = total.reasoning_tokens,
            .request_count = total.request_count,
            .models = models.items,
            .origins = total.origins,
            .activity = .{
                .api_duration_complete = total.api_duration_complete,
                .wall_duration_complete = total.wall_duration_complete,
                .code_complete = total.code_complete,
                .api_duration_ms = total.api_duration_ms,
                .wall_duration_ms = total.wall_duration_ms,
                .lines_added = total.lines_added,
                .lines_removed = total.lines_removed,
            },
        });
    }

    pub fn restore(
        self: *Usage,
        alloc: Allocator,
        source: Snapshot,
        session_started_at_ms: i64,
    ) !void {
        self.stopReconciliation();
        self.stopPublicationDrain();
        try validateSnapshot(source);

        var copied = try dupeSnapshotOwned(alloc, source);
        errdefer copied.deinit(alloc);

        self.mutex.lockUncancelable(io_mod.getIo());
        self.clearOwnedUnlocked(alloc);
        self.billing = copied.billing;
        self.api_duration_complete = copied.api_duration_complete;
        self.wall_duration_complete = copied.wall_duration_complete;
        self.code_complete = copied.code_complete;
        self.next_sequence = copied.next_sequence;
        self.settled_through_sequence = copied.settled_through_sequence;
        self.api_duration_ms = copied.api_duration_ms;
        // Wall time is derived from durable session creation; restoring a
        // checkpoint's elapsed value as well would count the same span twice.
        self.wall_duration_ms = 0;
        const now_ms = self.clock_ms();
        if (session_started_at_ms <= 0 or session_started_at_ms > now_ms) {
            self.wall_duration_complete = false;
            self.active_started_at_ms = now_ms;
        } else {
            self.active_started_at_ms = session_started_at_ms;
        }
        self.active_sequence_count = 0;
        self.latest_context_sequence = 0;
        self.latest_context_used = null;
        self.total_cost = copied.total_cost;
        self.input_tokens = copied.input_tokens;
        self.output_tokens = copied.output_tokens;
        self.cache_read_tokens = copied.cache_read_tokens;
        self.cache_write_tokens = copied.cache_write_tokens;
        self.cache_coverage = copied.cache_coverage;
        self.cache_turn_id = null;
        self.turn_cache_coverage = .{};
        self.reasoning_tokens = copied.reasoning_tokens;
        self.request_count = copied.request_count;
        self.billable_web_search_calls = copied.billable_web_search_calls;
        self.cost_estimated = copied.cost_estimated;
        self.origins = copied.origins;
        self.lines_added = copied.lines_added;
        self.lines_removed = copied.lines_removed;
        self.models = .fromOwnedSlice(copied.models);
        self.pending = .fromOwnedSlice(copied.pending);
        self.publication_backlog = .fromOwnedSlice(copied.publication_backlog);
        self.incident_count = copied.incidents.len;
        std.mem.copyForwards(
            usage_report.Incident,
            self.incidents[0..self.incident_count],
            copied.incidents,
        );
        mem_utils.free(alloc, copied.incidents);
        copied = undefined;
        self.dirty = false;
        self.mutex.unlock(io_mod.getIo());
        self.scheduleProfilePublicationDrain();
    }

    pub fn isDirty(self: *Usage) bool {
        self.finishReconciliationIfDone();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.dirty;
    }

    pub fn startDeferredReconciliation(
        self: *Usage,
        alloc: Allocator,
        reference: stream_provider.DeferredUsageReference,
        credential: []const u8,
    ) void {
        self.startReconciliationWithCredential(
            alloc,
            credential,
            .{
                .provider = reference.provider,
                .credential_identity = reference.credential_identity,
            },
        );
    }

    pub fn startHostManagedDeferredReconciliation(
        self: *Usage,
        alloc: Allocator,
        reference: stream_provider.DeferredUsageReference,
    ) void {
        self.startReconciliationWithCredential(
            alloc,
            null,
            .{
                .provider = reference.provider,
                .credential_identity = reference.credential_identity,
            },
        );
    }

    pub fn clearReconciliationCredential(self: *Usage) void {
        self.reconciliation_cancel.store(true, .seq_cst);
        self.reconciliation_mutex.lockUncancelable(io_mod.getIo());
        defer self.reconciliation_mutex.unlock(io_mod.getIo());
        self.reconciliation_cancel.store(true, .seq_cst);
        _ = self.reconciliation_work_epoch.fetchAdd(1, .seq_cst);
        const thread = self.reconciliation_thread;
        self.reconciliation_thread = null;
        if (thread) |handle| handle.join();
        self.reconciliation_done.store(true, .seq_cst);
        self.reconciliation_cancel.store(false, .seq_cst);
        self.reconciliation_key_digest = null;
        self.reconciliation_authority = null;
        self.reconciliation_credential_blocked = true;
    }

    fn startReconciliationWithCredential(
        self: *Usage,
        alloc: Allocator,
        credential: ?[]const u8,
        authority: ReconciliationAuthority,
    ) void {
        if (credential) |api_key| if (api_key.len == 0) return;
        const key_digest = if (credential) |api_key|
            reconciliationKeyDigest(api_key)
        else
            hostManagedReconciliationDigest();
        self.reconciliation_mutex.lockUncancelable(io_mod.getIo());
        defer self.reconciliation_mutex.unlock(io_mod.getIo());
        if (self.reconciliation_credential_blocked) return;
        const same_key = if (self.reconciliation_key_digest) |active_digest|
            std.mem.eql(u8, &active_digest, &key_digest)
        else
            false;
        const same_authority = if (self.reconciliation_authority) |active|
            active.eql(authority)
        else
            false;
        if (self.reconciliation_key_digest != null and !same_key) return;
        _ = self.reconciliation_work_epoch.fetchAdd(1, .seq_cst);
        if (self.reconciliation_thread) |thread| {
            if (same_key and same_authority and !self.reconciliation_done.load(.seq_cst)) return;
            self.reconciliation_cancel.store(true, .seq_cst);
            self.reconciliation_thread = null;
            thread.join();
            self.reconciliation_done.store(true, .seq_cst);
            self.reconciliation_cancel.store(false, .seq_cst);
        }
        self.reconciliation_key_digest = key_digest;
        self.reconciliation_authority = authority;
        self.mutex.lockUncancelable(io_mod.getIo());
        const still_has_pending = self.pending.items.len > 0;
        self.mutex.unlock(io_mod.getIo());
        if (!still_has_pending) return;

        self.reconciliation_cancel.store(false, .seq_cst);
        self.reconciliation_done.store(false, .seq_cst);
        self.reconciliation_thread = io_mod.spawnThread(
            .{},
            reconciliationThreadMain,
            .{ self, alloc, authority },
        ) catch |err| {
            self.reconciliation_done.store(true, .seq_cst);
            telemetry.log(.err, "session", .{}, "usage reconciliation start failed reason={s}", .{@errorName(err)});
            return;
        };
    }

    pub fn cancelReconciliation(self: *Usage) void {
        self.stopReconciliation();
    }

    /// Gives the current worker a bounded drain, then cancels it so one-shot
    /// hosts can persist prompt results without turning exit into an API wait.
    pub fn finishReconciliationBeforeShutdown(self: *Usage) void {
        for (0..shutdown_reconciliation_budget_ms / 5) |_| {
            if (self.reconciliation_done.load(.seq_cst)) {
                self.finishReconciliationIfDone();
                return;
            }
            io_mod.sleep(5 * std.time.ns_per_ms) catch break;
        }
        self.stopReconciliation();
    }

    pub fn finishProfilePublicationsBeforeShutdown(self: *Usage) void {
        self.stopPublicationDrain();
        self.flushProfilePublications();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.publication_backlog.items.len > 0) {
            telemetry.log(.warn, "session", .{}, "usage profile publication incomplete facts={d}", .{self.publication_backlog.items.len});
        }
    }

    fn finishReconciliationIfDone(self: *Usage) void {
        if (!self.reconciliation_done.load(.seq_cst)) return;
        self.reconciliation_mutex.lockUncancelable(io_mod.getIo());
        if (!self.reconciliation_done.load(.seq_cst)) {
            self.reconciliation_mutex.unlock(io_mod.getIo());
            return;
        }
        const thread = self.reconciliation_thread;
        self.reconciliation_thread = null;
        if (thread) |handle| {
            self.reconciliation_cancel.store(true, .seq_cst);
            handle.join();
            self.reconciliation_cancel.store(false, .seq_cst);
        }
        self.reconciliation_done.store(true, .seq_cst);
        self.reconciliation_mutex.unlock(io_mod.getIo());
    }

    fn stopReconciliation(self: *Usage) void {
        self.reconciliation_cancel.store(true, .seq_cst);
        self.reconciliation_mutex.lockUncancelable(io_mod.getIo());
        self.reconciliation_cancel.store(true, .seq_cst);
        const thread = self.reconciliation_thread;
        self.reconciliation_thread = null;
        if (thread) |handle| handle.join();
        self.reconciliation_done.store(true, .seq_cst);
        self.reconciliation_cancel.store(false, .seq_cst);
        self.reconciliation_mutex.unlock(io_mod.getIo());
    }

    fn markBillingIncomplete(self: *Usage) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.billing = .incomplete;
        self.recordIncidentUnlocked(.incomplete, @max(self.clock_ms(), 0), .general);
        self.markDirtyUnlocked();
    }

    fn rejectPendingGeneration(self: *Usage, alloc: Allocator, id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const pending_index = for (self.pending.items, 0..) |pending, index| {
            if (std.mem.eql(u8, pending.id, id)) break index;
        } else null;
        if (pending_index) |index| {
            var removed = self.pending.orderedRemove(index);
            self.recordIncidentUnlocked(
                .incomplete,
                removed.observed_at_ms orelse self.clock_ms(),
                removed.feature_origin,
            );
            removed.deinit(alloc);
        }
        self.billing = .incomplete;
        self.markDirtyUnlocked();
        self.mutex.unlock(io_mod.getIo());
        self.flushProfilePublications();
    }

    pub fn markCodeIncomplete(self: *Usage) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.code_complete = false;
        self.markDirtyUnlocked();
    }

    pub fn markClean(self: *Usage, persisted: Snapshot) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.root_checkpoints.items.len != 0) {
            if (persisted.checkpoint_revision != self.checkpoint_revision or self.active_sequence_count != 0) return;
        } else if (!self.matchesSnapshotUnlocked(persisted)) return;
        self.dirty = false;
    }

    fn markDirtyUnlocked(self: *Usage) void {
        self.dirty = true;
        self.checkpoint_revision +%= 1;
    }

    fn failOverflow(self: *Usage) error{UsageOverflow} {
        self.billing = .incomplete;
        self.markDirtyUnlocked();
        return error.UsageOverflow;
    }

    fn identifierBytesUnlocked(self: *const Usage) usize {
        var total: usize = 0;
        for (self.models.items) |model| total += model.model.len;
        for (self.pending.items) |generation| {
            total += generation.id.len;
            total += generation.origin.len;
            if (generation.team) |team| total += team.len;
            if (generation.account_id) |account_id| total += account_id.len;
        }
        for (self.publication_backlog.items) |fact| {
            total += fact.id.len;
            total += fact.model.len;
        }
        return total;
    }

    fn matchesSnapshotUnlocked(self: *const Usage, snapshot_value: Snapshot) bool {
        if (self.active_sequence_count > 0) return false;
        if (self.billing != snapshot_value.billing or
            self.api_duration_complete != snapshot_value.api_duration_complete or
            self.wall_duration_complete != snapshot_value.wall_duration_complete or
            self.code_complete != snapshot_value.code_complete or
            self.next_sequence != snapshot_value.next_sequence or
            self.settled_through_sequence != snapshot_value.settled_through_sequence or
            self.api_duration_ms != snapshot_value.api_duration_ms or
            self.total_cost != snapshot_value.total_cost or
            self.input_tokens != snapshot_value.input_tokens or
            self.output_tokens != snapshot_value.output_tokens or
            self.cache_read_tokens != snapshot_value.cache_read_tokens or
            self.cache_write_tokens != snapshot_value.cache_write_tokens or
            self.reasoning_tokens != snapshot_value.reasoning_tokens or
            self.request_count != snapshot_value.request_count or
            self.billable_web_search_calls != snapshot_value.billable_web_search_calls or
            self.cost_estimated != snapshot_value.cost_estimated or
            !std.meta.eql(self.origins, snapshot_value.origins) or
            self.lines_added != snapshot_value.lines_added or
            self.lines_removed != snapshot_value.lines_removed or
            self.models.items.len != snapshot_value.models.len or
            self.pending.items.len != snapshot_value.pending.len or
            self.publication_backlog.items.len != snapshot_value.publication_backlog.len or
            self.incident_count != snapshot_value.incidents.len)
        {
            return false;
        }
        for (self.models.items, snapshot_value.models) |model, saved| {
            if (!std.mem.eql(u8, model.model, saved.model) or
                model.first_sequence != saved.first_sequence or
                model.total_cost != saved.total_cost or
                model.input_tokens != saved.input_tokens or
                model.output_tokens != saved.output_tokens or
                model.cache_read_tokens != saved.cache_read_tokens or
                model.cache_write_tokens != saved.cache_write_tokens or
                model.reasoning_tokens != saved.reasoning_tokens or
                model.request_count != saved.request_count or
                model.billable_web_search_calls != saved.billable_web_search_calls or
                model.cost_estimated != saved.cost_estimated)
            {
                return false;
            }
        }
        for (self.pending.items, snapshot_value.pending) |generation, saved| {
            if (!std.mem.eql(u8, generation.id, saved.id) or
                generation.sequence != saved.sequence or
                generation.feature_origin != saved.feature_origin or
                !std.mem.eql(u8, generation.origin, saved.origin) or
                !mem_utils.optionalEql(generation.team, saved.team) or
                !generation.provider.same_authority(saved.provider) or
                generation.credential_source != saved.credential_source or
                !optionalCredentialIdentitiesEqual(generation.credential_identity, saved.credential_identity) or
                !mem_utils.optionalEql(generation.account_id, saved.account_id) or
                generation.observed_at_ms != saved.observed_at_ms)
            {
                return false;
            }
        }
        for (self.publication_backlog.items, snapshot_value.publication_backlog) |fact, saved| {
            if (!usage_report.GenerationFact.eql(fact, saved)) return false;
        }
        for (self.incidents[0..self.incident_count], snapshot_value.incidents) |incident, saved| {
            if (incident.occurred_at_ms != saved.occurred_at_ms or
                incident.completeness != saved.completeness or
                incident.feature_origin != saved.feature_origin)
            {
                return false;
            }
        }
        return true;
    }

    fn clearOwned(self: *Usage, alloc: Allocator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearOwnedUnlocked(alloc);
    }

    fn clearOwnedUnlocked(self: *Usage, alloc: Allocator) void {
        for (self.root_checkpoints.items) |*root| root.snapshot.deinit(alloc);
        self.root_checkpoints.deinit(alloc);
        self.root_checkpoints = .empty;
        self.checkpoint_revision +%= 1;
        for (self.models.items) |*model| model.deinit(alloc);
        self.models.deinit(alloc);
        self.models = .empty;
        for (self.pending.items) |*generation| generation.deinit(alloc);
        self.pending.deinit(alloc);
        self.pending = .empty;
        for (self.publication_backlog.items) |*fact| fact.deinit(alloc);
        self.publication_backlog.deinit(alloc);
        self.publication_backlog = .empty;
    }
};

/// Root sequences are local. Offset their recovery identities into disjoint
/// ranges only in the canonical snapshot; the live root and provider retain
/// their original sequence, credential authority and feature attribution.
fn mergeRootSnapshotOwned(alloc: Allocator, total: *Snapshot, root: Snapshot) !void {
    const offset = total.next_sequence - 1;
    const next = std.math.add(u64, total.next_sequence, root.next_sequence - 1) catch return error.UsageOverflow;
    if (total.settled_through_sequence == offset) {
        total.settled_through_sequence = std.math.add(u64, offset, root.settled_through_sequence) catch return error.UsageOverflow;
    }
    total.next_sequence = next;
    total.billing = worseAvailability(total.billing, root.billing);
    total.api_duration_complete = total.api_duration_complete and root.api_duration_complete;
    total.code_complete = total.code_complete and root.code_complete;
    // Roots overlap in wall time. Only the canonical session owns that clock.
    inline for (.{ "api_duration_ms", "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "billable_web_search_calls", "lines_added", "lines_removed" }) |field| {
        @field(total, field) = std.math.add(u64, @field(total, field), @field(root, field)) catch return error.UsageOverflow;
    }
    total.reasoning_tokens = try addOptionalCounter(total.reasoning_tokens, root.reasoning_tokens);
    total.request_count = try addOptionalCounter(total.request_count, root.request_count);
    total.cache_coverage.merge(root.cache_coverage);
    total.total_cost += root.total_cost;
    if (!std.math.isFinite(total.total_cost)) return error.UsageOverflow;
    total.cost_estimated = total.cost_estimated or root.cost_estimated;
    for (std.enums.values(FeatureOrigin)) |origin| {
        try total.origins.getPtr(origin).merge(root.origins.get(origin));
    }

    for (root.models) |model| {
        const existing = for (total.models) |*row| {
            if (std.mem.eql(u8, row.model, model.model)) break row;
        } else null;
        if (existing) |row| {
            inline for (.{ "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "billable_web_search_calls" }) |field| {
                @field(row, field) = std.math.add(u64, @field(row, field), @field(model, field)) catch return error.UsageOverflow;
            }
            row.reasoning_tokens = try addOptionalCounter(row.reasoning_tokens, model.reasoning_tokens);
            row.request_count = try addOptionalCounter(row.request_count, model.request_count);
            row.total_cost += model.total_cost;
            if (!std.math.isFinite(row.total_cost)) return error.UsageOverflow;
            row.cost_estimated = row.cost_estimated or model.cost_estimated;
        } else {
            if (total.models.len == max_models) return error.UsageCapacityExceeded;
            var copy = try model.dupe(alloc);
            errdefer copy.deinit(alloc);
            copy.first_sequence = std.math.add(u64, offset, model.first_sequence) catch return error.UsageOverflow;
            total.models = try alloc.realloc(total.models, total.models.len + 1);
            total.models[total.models.len - 1] = copy;
        }
    }
    for (root.pending) |pending| {
        if (total.pending.len == max_pending_generations) return error.UsageCapacityExceeded;
        for (total.pending) |existing| {
            if (std.mem.eql(u8, existing.id, pending.id)) return error.ConflictingGenerationIdentity;
        }
        var copy = try pending.dupe(alloc);
        errdefer copy.deinit(alloc);
        copy.sequence = std.math.add(u64, offset, pending.sequence) catch return error.UsageOverflow;
        total.pending = try alloc.realloc(total.pending, total.pending.len + 1);
        total.pending[total.pending.len - 1] = copy;
    }
    for (root.publication_backlog) |fact| {
        const duplicate = for (total.publication_backlog) |existing| {
            if (!std.mem.eql(u8, existing.id, fact.id)) continue;
            if (!usage_report.GenerationFact.eql(existing, fact)) return error.ConflictingGenerationRecord;
            break true;
        } else false;
        if (duplicate) continue;
        if (total.publication_backlog.len == max_publication_backlog) return error.UsageCapacityExceeded;
        var copy = try fact.dupe(alloc);
        errdefer copy.deinit(alloc);
        total.publication_backlog = try alloc.realloc(total.publication_backlog, total.publication_backlog.len + 1);
        total.publication_backlog[total.publication_backlog.len - 1] = copy;
    }
    for (root.incidents) |incident| try appendIncidentOwned(alloc, total, incident);
    try validateSnapshot(total.*);
}

const ReconciliationAuthority = struct {
    provider: model_provider.ProviderId,
    credential_identity: ?credential_authority.Identity,

    fn eql(self: ReconciliationAuthority, other: ReconciliationAuthority) bool {
        return self.provider.same_authority(other.provider) and
            optionalCredentialIdentitiesEqual(self.credential_identity, other.credential_identity);
    }
};

/// Merges model rows by model name; rows borrow the source model names.
fn addModelRows(
    alloc: Allocator,
    rows: *std.ArrayList(usage_report.SessionModelSource),
    models: []const ModelAggregate,
) !void {
    for (models) |model| {
        const row = for (rows.items) |*existing| {
            if (std.mem.eql(u8, existing.model, model.model)) break existing;
        } else row: {
            try rows.append(alloc, .{
                .model = model.model,
                .total_cost = 0,
                .input_tokens = 0,
                .output_tokens = 0,
                .cache_read_tokens = 0,
                .cache_write_tokens = 0,
                .reasoning_tokens = 0,
                .request_count = 0,
            });
            break :row &rows.items[rows.items.len - 1];
        };
        row.total_cost += model.total_cost;
        row.cost_estimated = row.cost_estimated or model.cost_estimated;
        row.input_tokens +|= model.input_tokens;
        row.output_tokens +|= model.output_tokens;
        row.cache_read_tokens +|= model.cache_read_tokens;
        row.cache_write_tokens +|= model.cache_write_tokens;
        row.reasoning_tokens = addOptional(row.reasoning_tokens, model.reasoning_tokens);
        row.request_count = addOptional(row.request_count, model.request_count);
    }
}

/// Unknown in either operand makes the sum unknown.
fn addOptional(first: ?u64, second: ?u64) ?u64 {
    return (first orelse return null) +| (second orelse return null);
}

/// The least complete of two billing windows.
fn worseAvailability(first: Availability, second: Availability) Availability {
    return @enumFromInt(@max(@intFromEnum(first), @intFromEnum(second)));
}

pub fn validateSnapshot(snapshot: Snapshot) !void {
    if (snapshot.next_sequence == 0) return error.InvalidUsageSnapshot;
    if (snapshot.cache_coverage.read_tokens > snapshot.cache_coverage.input_tokens or
        (snapshot.cache_coverage.requests == 0 and (snapshot.cache_coverage.input_tokens != 0 or snapshot.cache_coverage.read_tokens != 0))) return error.InvalidUsageSnapshot;
    if (snapshot.settled_through_sequence >= snapshot.next_sequence) {
        return error.InvalidUsageSnapshot;
    }
    if (!std.math.isFinite(snapshot.total_cost) or snapshot.total_cost < 0) {
        return error.InvalidUsageSnapshot;
    }
    for (snapshot.origins.values) |origin| {
        const settled = origin.settled;
        if (origin.invocation_count >= snapshot.next_sequence or
            origin.unbilled_count > origin.invocation_count or
            settled.request_count > origin.invocation_count - origin.unbilled_count or
            !std.math.isFinite(settled.total_cost) or settled.total_cost < 0 or
            settled.total_cost > snapshot.total_cost + @max(1e-12, snapshot.total_cost * 1e-12) or
            settled.input_tokens > snapshot.input_tokens or
            settled.output_tokens > snapshot.output_tokens or
            settled.cache_read_tokens > snapshot.cache_read_tokens or
            settled.cache_write_tokens > snapshot.cache_write_tokens or
            settled.cache_read_tokens > settled.input_tokens or
            settled.cache_write_tokens > settled.input_tokens)
        {
            return error.InvalidUsageSnapshot;
        }
        if (settled.reasoning_tokens) |reasoning| {
            if (reasoning > settled.output_tokens) return error.InvalidUsageSnapshot;
        }
        if (snapshot.request_count) |requests| {
            if (settled.request_count > requests) return error.InvalidUsageSnapshot;
        }
    }
    if (snapshot.models.len > max_models or
        snapshot.pending.len > max_pending_generations or
        snapshot.publication_backlog.len > max_publication_backlog or
        snapshot.incidents.len > max_usage_incidents)
    {
        return error.UsageCapacityExceeded;
    }
    if (snapshot.billing == .complete and snapshot.pending.len != 0) {
        return error.InvalidUsageSnapshot;
    }
    if (snapshot.billing == .pending and snapshot.pending.len == 0) {
        return error.InvalidUsageSnapshot;
    }
    var identifier_bytes: usize = 0;
    var input_tokens: u64 = 0;
    var output_tokens: u64 = 0;
    var cache_read_tokens: u64 = 0;
    var cache_write_tokens: u64 = 0;
    var reasoning_tokens: ?u64 = if (snapshot.reasoning_tokens == null)
        null
    else
        0;
    var request_count: ?u64 = if (snapshot.request_count == null)
        null
    else
        0;
    var billable_web_search_calls: u64 = 0;
    var total_cost: f64 = 0;
    for (snapshot.models, 0..) |model, index| {
        try validateModel(model.model);
        if (model.first_sequence == 0 or model.first_sequence >= snapshot.next_sequence) {
            return error.InvalidUsageSnapshot;
        }
        if (!std.math.isFinite(model.total_cost) or model.total_cost < 0) {
            return error.InvalidUsageSnapshot;
        }
        total_cost += model.total_cost;
        if (!std.math.isFinite(total_cost)) return error.InvalidUsageSnapshot;
        identifier_bytes = std.math.add(usize, identifier_bytes, model.model.len) catch
            return error.UsageCapacityExceeded;
        input_tokens = std.math.add(u64, input_tokens, model.input_tokens) catch
            return error.InvalidUsageSnapshot;
        output_tokens = std.math.add(u64, output_tokens, model.output_tokens) catch
            return error.InvalidUsageSnapshot;
        cache_read_tokens = std.math.add(u64, cache_read_tokens, model.cache_read_tokens) catch
            return error.InvalidUsageSnapshot;
        cache_write_tokens = std.math.add(u64, cache_write_tokens, model.cache_write_tokens) catch
            return error.InvalidUsageSnapshot;
        reasoning_tokens = addOptionalCounter(
            reasoning_tokens,
            model.reasoning_tokens,
        ) catch return error.InvalidUsageSnapshot;
        request_count = addOptionalCounter(
            request_count,
            model.request_count,
        ) catch return error.InvalidUsageSnapshot;
        if (model.cache_read_tokens > model.input_tokens or
            model.cache_write_tokens > model.input_tokens)
        {
            return error.InvalidUsageSnapshot;
        }
        if (model.reasoning_tokens) |reasoning| {
            if (reasoning > model.output_tokens) return error.InvalidUsageSnapshot;
        }
        billable_web_search_calls = std.math.add(
            u64,
            billable_web_search_calls,
            model.billable_web_search_calls,
        ) catch return error.InvalidUsageSnapshot;
        for (snapshot.models[0..index]) |prior| {
            if (std.mem.eql(u8, prior.model, model.model)) return error.InvalidUsageSnapshot;
        }
        if (index > 0 and
            snapshot.models[index - 1].first_sequence >= model.first_sequence)
        {
            return error.InvalidUsageSnapshot;
        }
    }
    if (input_tokens != snapshot.input_tokens or
        output_tokens != snapshot.output_tokens or
        cache_read_tokens != snapshot.cache_read_tokens or
        cache_write_tokens != snapshot.cache_write_tokens or
        reasoning_tokens != snapshot.reasoning_tokens or
        request_count != snapshot.request_count or
        billable_web_search_calls != snapshot.billable_web_search_calls)
    {
        return error.InvalidUsageSnapshot;
    }
    const cost_tolerance = @max(1e-12, snapshot.total_cost * 1e-12);
    if (@abs(total_cost - snapshot.total_cost) > cost_tolerance) {
        return error.InvalidUsageSnapshot;
    }
    for (snapshot.pending, 0..) |generation, index| {
        try validateGenerationId(generation.id);
        try validateOrigin(generation.origin);
        if (generation.team) |team| try validateTeam(team);
        if (generation.account_id) |account_id| try validateIdentifier(account_id);
        if (generation.credential_identity != null and generation.credential_source == null) {
            return error.InvalidUsageSnapshot;
        }
        if (generation.credential_source) |source| {
            if (!model_provider.authorizesCredential(generation.provider, source)) {
                return error.InvalidUsageSnapshot;
            }
        }
        if (generation.sequence == 0 or generation.sequence >= snapshot.next_sequence) {
            return error.InvalidUsageSnapshot;
        }
        if (generation.observed_at_ms) |observed_at_ms| {
            if (observed_at_ms < 0) return error.InvalidUsageSnapshot;
        }
        identifier_bytes = std.math.add(usize, identifier_bytes, generation.id.len) catch
            return error.UsageCapacityExceeded;
        identifier_bytes = std.math.add(usize, identifier_bytes, generation.origin.len) catch
            return error.UsageCapacityExceeded;
        if (generation.team) |team| {
            identifier_bytes = std.math.add(usize, identifier_bytes, team.len) catch
                return error.UsageCapacityExceeded;
        }
        if (generation.account_id) |account_id| {
            identifier_bytes = std.math.add(usize, identifier_bytes, account_id.len) catch
                return error.UsageOverflow;
        }
        for (snapshot.pending[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, generation.id) or
                prior.sequence == generation.sequence)
            {
                return error.InvalidUsageSnapshot;
            }
        }
    }
    for (snapshot.publication_backlog, 0..) |fact, index| {
        usage_report.validateFact(fact) catch return error.InvalidUsageSnapshot;
        identifier_bytes = std.math.add(usize, identifier_bytes, fact.id.len) catch
            return error.UsageCapacityExceeded;
        identifier_bytes = std.math.add(usize, identifier_bytes, fact.model.len) catch
            return error.UsageCapacityExceeded;
        for (snapshot.publication_backlog[0..index]) |prior| {
            if (!std.mem.eql(u8, prior.id, fact.id)) continue;
            return error.InvalidUsageSnapshot;
        }
    }
    for (snapshot.incidents) |incident| {
        if (incident.occurred_at_ms < 0 or
            (incident.completeness != .pending and
                incident.completeness != .incomplete))
        {
            return error.InvalidUsageSnapshot;
        }
    }
    if (identifier_bytes > max_identifier_bytes) return error.UsageCapacityExceeded;
}

pub fn appendIncidentOwned(
    alloc: Allocator,
    snapshot: *Snapshot,
    incident: usage_report.Incident,
) !void {
    if (incident.occurred_at_ms < 0 or
        (incident.completeness != .pending and
            incident.completeness != .incomplete))
    {
        return error.InvalidUsageSnapshot;
    }
    for (snapshot.incidents) |existing| {
        if (existing.occurred_at_ms == incident.occurred_at_ms and
            existing.completeness == incident.completeness and
            existing.feature_origin == incident.feature_origin)
        {
            return;
        }
    }

    if (snapshot.incidents.len == max_usage_incidents) {
        var newest_at_ms = incident.occurred_at_ms;
        var origins = std.EnumSet(FeatureOrigin).initOne(incident.feature_origin);
        for (snapshot.incidents) |existing| {
            newest_at_ms = @max(newest_at_ms, existing.occurred_at_ms);
            origins.insert(existing.feature_origin);
        }
        const next = try alloc.alloc(usage_report.Incident, origins.count());
        var index: usize = 0;
        for (std.enums.values(FeatureOrigin)) |origin| {
            if (!origins.contains(origin)) continue;
            next[index] = .{
                .occurred_at_ms = newest_at_ms,
                .completeness = .incomplete,
                .feature_origin = origin,
            };
            index += 1;
        }
        mem_utils.free(alloc, snapshot.incidents);
        snapshot.incidents = next;
        return;
    }

    const next = try alloc.alloc(
        usage_report.Incident,
        snapshot.incidents.len + 1,
    );
    std.mem.copyForwards(
        usage_report.Incident,
        next[0..snapshot.incidents.len],
        snapshot.incidents,
    );
    next[snapshot.incidents.len] = incident;
    mem_utils.free(alloc, snapshot.incidents);
    snapshot.incidents = next;
}

/// Returns whether two snapshots have the same rollback-readable usage shape.
pub fn rollbackProjectionEql(first: Snapshot, second: Snapshot) bool {
    return billingProjectionEql(first, second) and
        first.api_duration_complete == second.api_duration_complete and
        first.wall_duration_complete == second.wall_duration_complete and
        first.code_complete == second.code_complete and
        first.api_duration_ms == second.api_duration_ms and
        first.wall_duration_ms == second.wall_duration_ms and
        first.lines_added == second.lines_added and
        first.lines_removed == second.lines_removed;
}

/// Returns whether two current-schema snapshots contain the same usage state.
pub fn snapshotEql(first: Snapshot, second: Snapshot) bool {
    if (!rollbackProjectionEql(first, second) or
        first.reasoning_tokens != second.reasoning_tokens or
        first.request_count != second.request_count or
        first.cost_estimated != second.cost_estimated or
        !std.meta.eql(first.cache_coverage, second.cache_coverage) or
        !std.meta.eql(first.origins, second.origins) or
        first.publication_backlog.len != second.publication_backlog.len or
        first.incidents.len != second.incidents.len)
    {
        return false;
    }
    for (first.models, second.models) |left, right| {
        if (left.reasoning_tokens != right.reasoning_tokens or
            left.request_count != right.request_count or
            left.cost_estimated != right.cost_estimated)
        {
            return false;
        }
    }
    for (first.pending, second.pending) |left, right| {
        if (left.observed_at_ms != right.observed_at_ms or left.feature_origin != right.feature_origin) return false;
    }
    for (first.publication_backlog, second.publication_backlog) |left, right| {
        if (!usage_report.GenerationFact.eql(left, right)) return false;
    }
    for (first.incidents, second.incidents) |left, right| {
        if (left.occurred_at_ms != right.occurred_at_ms or
            left.completeness != right.completeness or
            left.feature_origin != right.feature_origin)
        {
            return false;
        }
    }
    return true;
}

/// Returns whether two snapshots have the same billing-relevant projection.
pub fn billingProjectionEql(first: Snapshot, second: Snapshot) bool {
    if (first.billing != second.billing or
        first.next_sequence != second.next_sequence or
        first.settled_through_sequence != second.settled_through_sequence or
        first.total_cost != second.total_cost or
        first.input_tokens != second.input_tokens or
        first.output_tokens != second.output_tokens or
        first.cache_read_tokens != second.cache_read_tokens or
        first.cache_write_tokens != second.cache_write_tokens or
        first.billable_web_search_calls !=
            second.billable_web_search_calls or
        first.models.len != second.models.len or
        first.pending.len != second.pending.len)
    {
        return false;
    }
    for (first.models, second.models) |left, right| {
        if (!std.mem.eql(u8, left.model, right.model) or
            left.first_sequence != right.first_sequence or
            left.total_cost != right.total_cost or
            left.input_tokens != right.input_tokens or
            left.output_tokens != right.output_tokens or
            left.cache_read_tokens != right.cache_read_tokens or
            left.cache_write_tokens != right.cache_write_tokens or
            left.billable_web_search_calls !=
                right.billable_web_search_calls)
        {
            return false;
        }
    }
    for (first.pending, second.pending) |left, right| {
        if (!std.mem.eql(u8, left.id, right.id) or
            left.sequence != right.sequence or
            !std.mem.eql(u8, left.origin, right.origin) or
            !mem_utils.optionalEql(left.team, right.team) or
            !left.provider.same_authority(right.provider) or
            left.credential_source != right.credential_source or
            !optionalCredentialIdentitiesEqual(left.credential_identity, right.credential_identity) or
            !mem_utils.optionalEql(left.account_id, right.account_id))
        {
            return false;
        }
    }
    return true;
}

pub fn writeSnapshot(writer: *std.Io.Writer, snapshot: Snapshot) !void {
    try validateSnapshot(snapshot);
    // Keep the durable session payload in the exact pre-usage-dashboard
    // shape. Older reirin binaries reject unknown snapshot fields instead of
    // ignoring them; richer metrics and recovery hints live in the validated
    // session sidecar.
    try writer.writeAll("{\"billing\":");
    try std.json.Stringify.value(@tagName(snapshot.billing), .{}, writer);
    try writer.print(
        ",\"api_duration_complete\":{s},\"wall_duration_complete\":{s},\"code_complete\":{s},\"next_sequence\":{d},\"settled_through_sequence\":{d},\"api_duration_ms\":{d},\"wall_duration_ms\":{d},\"total_cost\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"billable_web_search_calls\":{d},\"lines_added\":{d},\"lines_removed\":{d},\"models\":[",
        .{
            if (snapshot.api_duration_complete) "true" else "false",
            if (snapshot.wall_duration_complete) "true" else "false",
            if (snapshot.code_complete) "true" else "false",
            snapshot.next_sequence,
            snapshot.settled_through_sequence,
            snapshot.api_duration_ms,
            snapshot.wall_duration_ms,
            snapshot.total_cost,
            snapshot.input_tokens,
            snapshot.output_tokens,
            snapshot.cache_read_tokens,
            snapshot.cache_write_tokens,
            snapshot.billable_web_search_calls,
            snapshot.lines_added,
            snapshot.lines_removed,
        },
    );
    for (snapshot.models, 0..) |model, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll("{\"model\":");
        try std.json.Stringify.value(model.model, .{}, writer);
        try writer.print(
            ",\"first_sequence\":{d},\"total_cost\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"billable_web_search_calls\":{d}}}",
            .{
                model.first_sequence,
                model.total_cost,
                model.input_tokens,
                model.output_tokens,
                model.cache_read_tokens,
                model.cache_write_tokens,
                model.billable_web_search_calls,
            },
        );
    }
    try writer.writeAll("],\"pending\":[");
    for (snapshot.pending, 0..) |pending, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll("{\"id\":");
        try std.json.Stringify.value(pending.id, .{}, writer);
        try writer.print(",\"sequence\":{d},\"provider\":", .{pending.sequence});
        try std.json.Stringify.value(pending.provider.label(), .{}, writer);
        try writer.writeAll(",\"origin\":");
        try std.json.Stringify.value(pending.origin, .{}, writer);
        try writer.writeAll(",\"team\":");
        if (pending.team) |team| {
            try std.json.Stringify.value(team, .{}, writer);
        } else {
            try writer.writeAll("null");
        }
        try writePendingAuthority(writer, pending);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
}

/// Writes the current usage schema for storage outside the rollback-readable
/// session event stream.
pub fn writeRichSnapshot(writer: *std.Io.Writer, snapshot: Snapshot) !void {
    try validateSnapshot(snapshot);
    try writer.writeAll("{\"schema_version\":3,\"billing\":");
    try std.json.Stringify.value(@tagName(snapshot.billing), .{}, writer);
    try writer.print(
        ",\"api_duration_complete\":{s},\"wall_duration_complete\":{s},\"code_complete\":{s},\"next_sequence\":{d},\"settled_through_sequence\":{d},\"api_duration_ms\":{d},\"wall_duration_ms\":{d},\"total_cost\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"reasoning_tokens\":",
        .{
            if (snapshot.api_duration_complete) "true" else "false",
            if (snapshot.wall_duration_complete) "true" else "false",
            if (snapshot.code_complete) "true" else "false",
            snapshot.next_sequence,
            snapshot.settled_through_sequence,
            snapshot.api_duration_ms,
            snapshot.wall_duration_ms,
            snapshot.total_cost,
            snapshot.input_tokens,
            snapshot.output_tokens,
            snapshot.cache_read_tokens,
            snapshot.cache_write_tokens,
        },
    );
    try writeOptionalU64(writer, snapshot.reasoning_tokens);
    try writer.writeAll(",\"request_count\":");
    try writeOptionalU64(writer, snapshot.request_count);
    try writer.print(
        ",\"billable_web_search_calls\":{d},\"lines_added\":{d},\"lines_removed\":{d}",
        .{
            snapshot.billable_web_search_calls,
            snapshot.lines_added,
            snapshot.lines_removed,
        },
    );
    // Written only when set so billed-only snapshots keep their prior shape.
    if (snapshot.cost_estimated) try writer.writeAll(",\"cost_estimated\":true");
    if (snapshot.cache_coverage.requests > 0) {
        try writer.writeAll(",\"cache_coverage\":");
        try std.json.Stringify.value(snapshot.cache_coverage, .{}, writer);
    }
    var wrote_origins = false;
    for (std.enums.values(FeatureOrigin)) |origin| {
        const aggregate = snapshot.origins.get(origin);
        if (!aggregate.hasUsage()) continue;
        try writer.writeAll(if (wrote_origins) "," else ",\"origins\":{");
        try std.json.Stringify.value(@tagName(origin), .{}, writer);
        try writer.writeByte(':');
        try std.json.Stringify.value(aggregate, .{}, writer);
        wrote_origins = true;
    }
    if (wrote_origins) try writer.writeByte('}');
    try writer.writeAll(",\"models\":[");
    for (snapshot.models, 0..) |model, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll("{\"model\":");
        try std.json.Stringify.value(model.model, .{}, writer);
        try writer.print(
            ",\"first_sequence\":{d},\"total_cost\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"reasoning_tokens\":",
            .{
                model.first_sequence,
                model.total_cost,
                model.input_tokens,
                model.output_tokens,
                model.cache_read_tokens,
                model.cache_write_tokens,
            },
        );
        try writeOptionalU64(writer, model.reasoning_tokens);
        try writer.writeAll(",\"request_count\":");
        try writeOptionalU64(writer, model.request_count);
        try writer.print(
            ",\"billable_web_search_calls\":{d}",
            .{model.billable_web_search_calls},
        );
        if (model.cost_estimated) try writer.writeAll(",\"cost_estimated\":true");
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"pending\":[");
    for (snapshot.pending, 0..) |pending, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll("{\"id\":");
        try std.json.Stringify.value(pending.id, .{}, writer);
        try writer.print(",\"sequence\":{d},\"provider\":", .{pending.sequence});
        try std.json.Stringify.value(pending.provider.label(), .{}, writer);
        try writer.writeAll(",\"origin\":");
        try std.json.Stringify.value(pending.origin, .{}, writer);
        try writer.writeAll(",\"team\":");
        if (pending.team) |team| {
            try std.json.Stringify.value(team, .{}, writer);
        } else {
            try writer.writeAll("null");
        }
        try writePendingAuthority(writer, pending);
        if (pending.feature_origin != .general) {
            try writer.writeAll(",\"feature_origin\":");
            try std.json.Stringify.value(@tagName(pending.feature_origin), .{}, writer);
        }
        try writer.writeAll(",\"observed_at_ms\":");
        if (pending.observed_at_ms) |observed_at_ms| {
            try writer.print("{d}", .{observed_at_ms});
        } else {
            try writer.writeAll("null");
        }
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"publication_backlog\":[");
    for (snapshot.publication_backlog, 0..) |fact, index| {
        if (index > 0) try writer.writeByte(',');
        try generation_fact_codec.write(writer, fact);
    }
    try writer.writeAll("],\"incidents\":[");
    for (snapshot.incidents, 0..) |incident, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print(
            "{{\"occurred_at_ms\":{d},\"completeness\":",
            .{incident.occurred_at_ms},
        );
        try std.json.Stringify.value(@tagName(incident.completeness), .{}, writer);
        try generation_fact_codec.writeFeatureOrigin(writer, incident.feature_origin);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
}

fn writePendingAuthority(writer: *std.Io.Writer, pending: PendingGeneration) !void {
    try writer.writeAll(",\"credential_source\":");
    if (pending.credential_source) |source| {
        try std.json.Stringify.value(@tagName(source), .{}, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"credential_identity\":");
    if (pending.credential_identity) |identity| {
        const hex = std.fmt.bytesToHex(identity.bytes, .lower);
        try std.json.Stringify.value(&hex, .{}, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"account_id\":");
    if (pending.account_id) |account_id| {
        try std.json.Stringify.value(account_id, .{}, writer);
    } else {
        try writer.writeAll("null");
    }
}

/// Parses either the rollback-readable or current usage snapshot schema.
pub fn parseSnapshotValue(alloc: Allocator, value: std.json.Value) !Snapshot {
    var snapshot = try parseSnapshotFields(alloc, value);
    errdefer snapshot.deinit(alloc);
    try validateSnapshot(snapshot);
    return snapshot;
}

fn isThinSnapshot(value: std.json.Value) bool {
    return value == .object and value.object.count() == 18;
}

pub fn supports_snapshot_schema(schema_version: u64) bool {
    return schema_version == 3;
}

fn parseSnapshotFields(alloc: Allocator, value: std.json.Value) !Snapshot {
    if (value != .object) {
        return error.InvalidUsageSnapshot;
    }
    const thin = isThinSnapshot(value);
    const cost_estimated = if (thin) false else try parseCostEstimated(value.object);
    if (!thin) {
        const schema_version = try parseNonNegativeInteger(value.object.get("schema_version"));
        const expected_fields: usize = @as(usize, if (cost_estimated) 24 else 23) +
            @intFromBool(value.object.contains("origins")) +
            @intFromBool(value.object.contains("cache_coverage"));
        if (value.object.count() != expected_fields or !supports_snapshot_schema(schema_version)) {
            return error.InvalidUsageSnapshot;
        }
    }
    const billing_value = value.object.get("billing") orelse return error.InvalidUsageSnapshot;
    if (billing_value != .string) return error.InvalidUsageSnapshot;
    const billing = std.meta.stringToEnum(Availability, billing_value.string) orelse
        return error.InvalidUsageSnapshot;
    const api_complete = try parseBool(value.object.get("api_duration_complete"));
    const wall_complete = try parseBool(value.object.get("wall_duration_complete"));
    const code_complete = try parseBool(value.object.get("code_complete"));
    const next_sequence = try parseNonNegativeInteger(value.object.get("next_sequence"));
    const settled_through_sequence = try parseNonNegativeInteger(
        value.object.get("settled_through_sequence"),
    );
    const api_duration_ms = try parseNonNegativeInteger(value.object.get("api_duration_ms"));
    const wall_duration_ms = try parseNonNegativeInteger(value.object.get("wall_duration_ms"));
    const total_cost = try parseNonNegativeNumber(value.object.get("total_cost"));
    const input_tokens = try parseNonNegativeInteger(value.object.get("input_tokens"));
    const output_tokens = try parseNonNegativeInteger(value.object.get("output_tokens"));
    const cache_read_tokens = try parseNonNegativeInteger(value.object.get("cache_read_tokens"));
    const cache_write_tokens = try parseNonNegativeInteger(value.object.get("cache_write_tokens"));
    const reasoning_tokens = if (thin)
        null
    else blk: {
        const field = value.object.get("reasoning_tokens") orelse
            return error.InvalidUsageSnapshot;
        break :blk try parseOptionalNonNegativeInteger(field);
    };
    const request_count = if (thin)
        null
    else blk: {
        const field = value.object.get("request_count") orelse
            return error.InvalidUsageSnapshot;
        break :blk try parseOptionalNonNegativeInteger(field);
    };
    const billable_web_search_calls = try parseNonNegativeInteger(
        value.object.get("billable_web_search_calls"),
    );
    const lines_added = try parseNonNegativeInteger(value.object.get("lines_added"));
    const lines_removed = try parseNonNegativeInteger(value.object.get("lines_removed"));
    const models_value = value.object.get("models") orelse return error.InvalidUsageSnapshot;
    const pending_value = value.object.get("pending") orelse return error.InvalidUsageSnapshot;
    if (models_value != .array or pending_value != .array) return error.InvalidUsageSnapshot;
    if (models_value.array.items.len > max_models or pending_value.array.items.len > max_pending_generations) {
        return error.UsageCapacityExceeded;
    }

    const models = try parseModelAggregates(
        alloc,
        models_value.array.items,
        thin,
    );
    errdefer deinitModelAggregates(alloc, models);
    const pending = try parsePendingGenerations(alloc, pending_value.array.items);
    errdefer deinitPendingGenerations(alloc, pending);
    const publication_backlog = try parsePublicationBacklog(
        alloc,
        value.object,
        thin,
    );
    errdefer deinitPublicationBacklog(alloc, publication_backlog);
    const incidents = try parseUsageIncidents(alloc, value.object, thin);
    errdefer mem_utils.free(alloc, incidents);

    const snapshot = Snapshot{
        .billing = billing,
        .api_duration_complete = api_complete,
        .wall_duration_complete = wall_complete,
        .code_complete = code_complete,
        .next_sequence = next_sequence,
        .settled_through_sequence = settled_through_sequence,
        .api_duration_ms = api_duration_ms,
        .wall_duration_ms = wall_duration_ms,
        .total_cost = total_cost,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = cache_read_tokens,
        .cache_write_tokens = cache_write_tokens,
        .cache_coverage = if (value.object.get("cache_coverage")) |coverage| blk: {
            if (coverage != .object or coverage.object.count() != 3) return error.InvalidUsageSnapshot;
            break :blk .{
                .requests = try parseNonNegativeInteger(coverage.object.get("requests")),
                .input_tokens = try parseNonNegativeInteger(coverage.object.get("input_tokens")),
                .read_tokens = try parseNonNegativeInteger(coverage.object.get("read_tokens")),
            };
        } else .{},
        .reasoning_tokens = reasoning_tokens,
        .request_count = request_count,
        .billable_web_search_calls = billable_web_search_calls,
        .cost_estimated = cost_estimated,
        .origins = try parseOriginUsages(value.object, pending, next_sequence),
        .lines_added = lines_added,
        .lines_removed = lines_removed,
        .models = models,
        .pending = pending,
        .publication_backlog = publication_backlog,
        .incidents = incidents,
    };
    return snapshot;
}

fn parseModelAggregates(
    alloc: Allocator,
    values: []const std.json.Value,
    thin: bool,
) ![]ModelAggregate {
    const models = try alloc.alloc(ModelAggregate, values.len);
    var count: usize = 0;
    errdefer {
        for (models[0..count]) |*model| model.deinit(alloc);
        mem_utils.free(alloc, models);
    }
    for (values, 0..) |model_value, index| {
        if (model_value != .object) return error.InvalidUsageSnapshot;
        const model_cost_estimated = if (thin) false else try parseCostEstimated(model_value.object);
        const expected_model_fields: usize = if (thin) 8 else if (model_cost_estimated) 11 else 10;
        if (model_value.object.count() != expected_model_fields) {
            return error.InvalidUsageSnapshot;
        }
        const model_name = model_value.object.get("model") orelse return error.InvalidUsageSnapshot;
        if (model_name != .string) return error.InvalidUsageSnapshot;
        const first_sequence = try parseNonNegativeInteger(model_value.object.get("first_sequence"));
        const model_total_cost = try parseNonNegativeNumber(model_value.object.get("total_cost"));
        const model_input_tokens = try parseNonNegativeInteger(model_value.object.get("input_tokens"));
        const model_output_tokens = try parseNonNegativeInteger(model_value.object.get("output_tokens"));
        const model_cache_read_tokens = try parseNonNegativeInteger(model_value.object.get("cache_read_tokens"));
        const model_cache_write_tokens = try parseNonNegativeInteger(model_value.object.get("cache_write_tokens"));
        const model_reasoning_tokens = if (thin)
            null
        else blk: {
            const field = model_value.object.get("reasoning_tokens") orelse
                return error.InvalidUsageSnapshot;
            break :blk try parseOptionalNonNegativeInteger(field);
        };
        const model_request_count = if (thin)
            null
        else blk: {
            const field = model_value.object.get("request_count") orelse
                return error.InvalidUsageSnapshot;
            break :blk try parseOptionalNonNegativeInteger(field);
        };
        const model_web_search_calls = try parseNonNegativeInteger(
            model_value.object.get("billable_web_search_calls"),
        );
        models[index] = .{
            .model = try mem_utils.dupe(alloc, model_name.string),
            .first_sequence = first_sequence,
            .total_cost = model_total_cost,
            .input_tokens = model_input_tokens,
            .output_tokens = model_output_tokens,
            .cache_read_tokens = model_cache_read_tokens,
            .cache_write_tokens = model_cache_write_tokens,
            .reasoning_tokens = model_reasoning_tokens,
            .request_count = model_request_count,
            .billable_web_search_calls = model_web_search_calls,
            .cost_estimated = model_cost_estimated,
        };
        count += 1;
    }
    return models;
}

fn deinitModelAggregates(alloc: Allocator, models: []ModelAggregate) void {
    for (models) |*model| model.deinit(alloc);
    mem_utils.free(alloc, models);
}

/// The optional marker is written only as `true`; any other value is invalid.
fn parseCostEstimated(object: std.json.ObjectMap) !bool {
    const field = object.get("cost_estimated") orelse return false;
    if (field != .bool or !field.bool) return error.InvalidUsageSnapshot;
    return true;
}

fn parsePendingGenerations(
    alloc: Allocator,
    values: []const std.json.Value,
) ![]PendingGeneration {
    const pending = try alloc.alloc(PendingGeneration, values.len);
    var count: usize = 0;
    errdefer {
        for (pending[0..count]) |*generation| generation.deinit(alloc);
        mem_utils.free(alloc, pending);
    }
    for (values) |pending_entry| {
        if (pending_entry != .object) return error.InvalidUsageSnapshot;
        const has_observed_at = pending_entry.object.contains("observed_at_ms");
        const expected_pending_fields: usize = if (has_observed_at) 9 else 8;
        if (pending_entry.object.count() != expected_pending_fields + @intFromBool(pending_entry.object.contains("feature_origin"))) {
            return error.InvalidUsageSnapshot;
        }
        const id_value = pending_entry.object.get("id") orelse return error.InvalidUsageSnapshot;
        const origin_value = pending_entry.object.get("origin") orelse return error.InvalidUsageSnapshot;
        const team_value = pending_entry.object.get("team") orelse return error.InvalidUsageSnapshot;
        if (id_value != .string or origin_value != .string) return error.InvalidUsageSnapshot;
        const sequence = try parseNonNegativeInteger(pending_entry.object.get("sequence"));
        const observed_at_ms = if (!has_observed_at) null else blk: {
            const field = pending_entry.object.get("observed_at_ms") orelse
                return error.InvalidUsageSnapshot;
            break :blk try parseOptionalNonNegativeI64(field);
        };
        if (team_value != .null and team_value != .string) return error.InvalidUsageSnapshot;
        const provider = provider: {
            const field = pending_entry.object.get("provider") orelse return error.InvalidUsageSnapshot;
            if (field != .string) return error.InvalidUsageSnapshot;
            if (field.string.len == 0) break :provider model_provider.ProviderId.unselected;
            break :provider model_provider.parse(field.string) orelse return error.InvalidUsageSnapshot;
        };
        const id = try mem_utils.dupe(alloc, id_value.string);
        errdefer mem_utils.free(alloc, id);
        const origin = try mem_utils.dupe(alloc, origin_value.string);
        errdefer mem_utils.free(alloc, origin);
        const team = switch (team_value) {
            .null => null,
            .string => |text| try mem_utils.dupe(alloc, text),
            else => unreachable,
        };
        errdefer if (team) |text| mem_utils.free(alloc, text);
        const credential_source = try parseCredentialSourceOptional(pending_entry.object.get("credential_source"));
        const credential_identity = try parseCredentialIdentityOptional(pending_entry.object.get("credential_identity"));
        const account_id = try parseOptionalOwnedString(alloc, pending_entry.object.get("account_id"));
        errdefer if (account_id) |text| mem_utils.free(alloc, text);
        pending[count] = .{
            .id = id,
            .sequence = sequence,
            .provider = provider,
            .origin = origin,
            .team = team,
            .credential_source = credential_source,
            .credential_identity = credential_identity,
            .account_id = account_id,
            .observed_at_ms = observed_at_ms,
            .feature_origin = generation_fact_codec.parseFeatureOrigin(pending_entry.object.get("feature_origin")) catch return error.InvalidUsageSnapshot,
        };
        count += 1;
    }
    return pending;
}

fn deinitPendingGenerations(
    alloc: Allocator,
    pending: []PendingGeneration,
) void {
    for (pending) |*generation| generation.deinit(alloc);
    mem_utils.free(alloc, pending);
}

fn parsePublicationBacklog(
    alloc: Allocator,
    object: std.json.ObjectMap,
    thin: bool,
) ![]usage_report.GenerationFact {
    if (thin) return alloc.alloc(usage_report.GenerationFact, 0);
    const value = object.get("publication_backlog") orelse
        return error.InvalidUsageSnapshot;
    if (value != .array or value.array.items.len > max_publication_backlog) {
        return error.InvalidUsageSnapshot;
    }
    const backlog = try alloc.alloc(usage_report.GenerationFact, value.array.items.len);
    var count: usize = 0;
    errdefer {
        for (backlog[0..count]) |*fact| fact.deinit(alloc);
        mem_utils.free(alloc, backlog);
    }
    for (value.array.items, 0..) |fact, index| {
        backlog[index] = generation_fact_codec.parse(alloc, fact) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidGenerationFact => return error.InvalidUsageSnapshot,
        };
        count += 1;
    }
    return backlog;
}

fn deinitPublicationBacklog(
    alloc: Allocator,
    backlog: []usage_report.GenerationFact,
) void {
    for (backlog) |*fact| fact.deinit(alloc);
    mem_utils.free(alloc, backlog);
}

fn parseUsageIncidents(
    alloc: Allocator,
    object: std.json.ObjectMap,
    thin: bool,
) ![]usage_report.Incident {
    if (thin) return alloc.alloc(usage_report.Incident, 0);
    const value = object.get("incidents") orelse
        return error.InvalidUsageSnapshot;
    if (value != .array or value.array.items.len > max_usage_incidents) {
        return error.InvalidUsageSnapshot;
    }
    const incidents = try alloc.alloc(usage_report.Incident, value.array.items.len);
    errdefer mem_utils.free(alloc, incidents);
    for (value.array.items, 0..) |incident, index| {
        if (incident != .object or incident.object.count() != 2 + @as(usize, @intFromBool(incident.object.contains("feature_origin")))) {
            return error.InvalidUsageSnapshot;
        }
        const completeness_value = incident.object.get("completeness") orelse
            return error.InvalidUsageSnapshot;
        if (completeness_value != .string) return error.InvalidUsageSnapshot;
        const completeness = std.meta.stringToEnum(
            usage_report.Completeness,
            completeness_value.string,
        ) orelse return error.InvalidUsageSnapshot;
        incidents[index] = .{
            .occurred_at_ms = try parseNonNegativeI64(
                incident.object.get("occurred_at_ms"),
            ),
            .completeness = completeness,
            .feature_origin = generation_fact_codec.parseFeatureOrigin(incident.object.get("feature_origin")) catch return error.InvalidUsageSnapshot,
        };
    }
    return incidents;
}

fn parseOriginUsages(
    object: std.json.ObjectMap,
    pending: []const PendingGeneration,
    next_sequence: u64,
) !usage_report.OriginUsages {
    var origins: usage_report.OriginUsages = .initFill(.{});
    if (object.get("origins")) |value| {
        if (value != .object) return error.InvalidUsageSnapshot;
        var entries = value.object.iterator();
        while (entries.next()) |entry| {
            const origin = generation_fact_codec.parseOriginName(entry.key_ptr.*) catch return error.InvalidUsageSnapshot;
            origins.getPtr(origin).merge(try parseOriginUsage(entry.value_ptr.*)) catch return error.InvalidUsageSnapshot;
        }
        return origins;
    }
    // Thin snapshots do not retain origin attribution. Only pending calls
    // prove an origin; do not invent an origin breakdown of saved totals.
    origins.getPtr(.general).incomplete = next_sequence > 1;
    for (pending) |generation| {
        const aggregate = origins.getPtr(generation.feature_origin);
        aggregate.invocation_count += 1;
        aggregate.incomplete = true;
    }
    return origins;
}

fn parseOriginUsage(value: std.json.Value) !usage_report.OriginUsage {
    if (value != .object or value.object.count() != 4) return error.InvalidUsageSnapshot;
    const settled = value.object.get("settled") orelse return error.InvalidUsageSnapshot;
    if (settled != .object or settled.object.count() != 8) return error.InvalidUsageSnapshot;
    return .{
        .invocation_count = try parseNonNegativeInteger(value.object.get("invocation_count")),
        .unbilled_count = try parseNonNegativeInteger(value.object.get("unbilled_count")),
        .incomplete = try parseBool(value.object.get("incomplete")),
        .settled = .{
            .input_tokens = try parseNonNegativeInteger(settled.object.get("input_tokens")),
            .output_tokens = try parseNonNegativeInteger(settled.object.get("output_tokens")),
            .cache_read_tokens = try parseNonNegativeInteger(settled.object.get("cache_read_tokens")),
            .cache_write_tokens = try parseNonNegativeInteger(settled.object.get("cache_write_tokens")),
            .reasoning_tokens = try parseOptionalNonNegativeInteger(settled.object.get("reasoning_tokens") orelse return error.InvalidUsageSnapshot),
            .request_count = try parseNonNegativeInteger(settled.object.get("request_count")),
            .total_cost = try parseNonNegativeNumber(settled.object.get("total_cost")),
            .cost_estimated = try parseBool(settled.object.get("cost_estimated")),
        },
    };
}

fn parseBool(value: ?std.json.Value) !bool {
    const actual = value orelse return error.InvalidUsageSnapshot;
    if (actual != .bool) return error.InvalidUsageSnapshot;
    return actual.bool;
}

fn writeOptionalU64(writer: *std.Io.Writer, value: ?u64) !void {
    if (value) |number| {
        try writer.print("{d}", .{number});
    } else {
        try writer.writeAll("null");
    }
}

fn reconciliationThreadMain(
    usage: *Usage,
    alloc: Allocator,
    authority: ReconciliationAuthority,
) void {
    defer usage.reconciliation_done.store(true, .seq_cst);
    var observed_epoch = usage.reconciliation_work_epoch.load(.seq_cst);
    while (!usage.reconciliation_cancel.load(.seq_cst)) {
        reconcilePendingBlocking(
            usage,
            alloc,
            &usage.reconciliation_cancel,
            authority,
        );
        if (usage.reconciliation_cancel.load(.seq_cst)) return;
        const current_epoch = usage.reconciliation_work_epoch.load(.seq_cst);
        if (current_epoch != observed_epoch) {
            observed_epoch = current_epoch;
            continue;
        }
        usage.reconciliation_done.store(true, .seq_cst);
        if (usage.reconciliation_cancel.load(.seq_cst)) return;
        const confirmed_epoch = usage.reconciliation_work_epoch.load(.seq_cst);
        if (confirmed_epoch == observed_epoch) return;
        usage.reconciliation_done.store(false, .seq_cst);
        observed_epoch = confirmed_epoch;
    }
}

fn publicationDrainThreadMain(usage: *Usage) void {
    defer usage.publication_drain_done.store(true, .seq_cst);
    var observed_epoch = usage.publication_drain_epoch.load(.seq_cst);
    while (!usage.publication_drain_cancel.load(.seq_cst)) {
        usage.flushProfilePublications();
        if (usage.publication_drain_cancel.load(.seq_cst)) return;
        const current_epoch = usage.publication_drain_epoch.load(.seq_cst);
        if (current_epoch != observed_epoch) {
            observed_epoch = current_epoch;
            continue;
        }
        usage.publication_drain_done.store(true, .seq_cst);
        if (usage.publication_drain_cancel.load(.seq_cst)) return;
        const confirmed_epoch = usage.publication_drain_epoch.load(.seq_cst);
        if (confirmed_epoch == observed_epoch) return;
        usage.publication_drain_done.store(false, .seq_cst);
        observed_epoch = confirmed_epoch;
    }
}

fn reconciliationKeyDigest(api_key: []const u8) [Sha256.digest_length]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(api_key, &digest, .{});
    return digest;
}

fn hostManagedReconciliationDigest() [Sha256.digest_length]u8 {
    return reconciliationKeyDigest("reirin-host-managed-auth-v1");
}

fn reconcilePendingBlocking(
    usage: *Usage,
    alloc: Allocator,
    cancel_flag: *std.atomic.Value(bool),
    authority: ReconciliationAuthority,
) void {
    if (cancel_flag.load(.seq_cst)) return;
    var current = usage.snapshotLocal(alloc) catch |err| {
        telemetry.log(.err, "session", .{}, "usage reconciliation snapshot failed reason={s}", .{@errorName(err)});
        usage.markBillingIncomplete();
        return;
    };
    defer current.deinit(alloc);

    for (current.pending) |pending| {
        if (!pending.provider.same_authority(authority.provider) or
            !optionalCredentialIdentitiesEqual(
                pending.credential_identity,
                authority.credential_identity,
            ))
        {
            continue;
        }
        usage.rejectPendingGeneration(alloc, pending.id);
    }
}

fn addRecordToModel(model: *ModelAggregate, record: GenerationRecord, sequence: u64) !void {
    const total_cost = if (record.total_cost) |cost| model.total_cost + cost else model.total_cost;
    if (!std.math.isFinite(total_cost)) return error.UsageOverflow;
    const input_tokens = std.math.add(u64, model.input_tokens, record.input_tokens) catch
        return error.UsageOverflow;
    const output_tokens = std.math.add(u64, model.output_tokens, record.output_tokens) catch
        return error.UsageOverflow;
    const cache_read_tokens = std.math.add(u64, model.cache_read_tokens, record.cache_read_tokens) catch
        return error.UsageOverflow;
    const cache_write_tokens = std.math.add(u64, model.cache_write_tokens, record.cache_write_tokens) catch
        return error.UsageOverflow;
    const reasoning_tokens = try addOptionalCounter(
        model.reasoning_tokens,
        record.reasoning_tokens,
    );
    const request_count = if (model.request_count) |requests|
        std.math.add(u64, requests, 1) catch return error.UsageOverflow
    else
        null;
    const web_search_calls = std.math.add(
        u64,
        model.billable_web_search_calls,
        record.billable_web_search_calls,
    ) catch return error.UsageOverflow;
    model.total_cost = total_cost;
    model.input_tokens = input_tokens;
    model.output_tokens = output_tokens;
    model.cache_read_tokens = cache_read_tokens;
    model.cache_write_tokens = cache_write_tokens;
    model.reasoning_tokens = reasoning_tokens;
    model.request_count = request_count;
    model.billable_web_search_calls = web_search_calls;
    model.cost_estimated = model.cost_estimated or record.estimated;
    model.first_sequence = @min(model.first_sequence, sequence);
}

fn validateGenerationRecord(record: GenerationRecord) !void {
    usage_report.validateFact(generationFactBorrowed(record, .general)) catch {
        return error.InvalidGenerationRecord;
    };
}

fn generationFactBorrowed(record: GenerationRecord, feature_origin: FeatureOrigin) usage_report.GenerationFact {
    return .{
        .id = @constCast(record.id),
        .created_at_ms = record.created_at_ms,
        .model = @constCast(record.model),
        .input_tokens = record.input_tokens,
        .output_tokens = record.output_tokens,
        .cache_read_tokens = record.cache_read_tokens,
        .cache_write_tokens = record.cache_write_tokens,
        .reasoning_tokens = record.reasoning_tokens,
        .billable_web_search_calls = record.billable_web_search_calls,
        .total_cost = record.total_cost,
        .estimated = record.estimated,
        .feature_origin = feature_origin,
    };
}

fn generationRecordBorrowed(
    fact: usage_report.GenerationFact,
) GenerationRecord {
    return .{
        .id = fact.id,
        .created_at_ms = fact.created_at_ms,
        .model = fact.model,
        .total_cost = fact.total_cost,
        .input_tokens = fact.input_tokens,
        .output_tokens = fact.output_tokens,
        .cache_read_tokens = fact.cache_read_tokens,
        .cache_write_tokens = fact.cache_write_tokens,
        .reasoning_tokens = fact.reasoning_tokens,
        .billable_web_search_calls = fact.billable_web_search_calls,
        .estimated = fact.estimated,
    };
}

fn addOptionalCounter(first: ?u64, second: ?u64) error{UsageOverflow}!?u64 {
    if (first == null or second == null) return null;
    return std.math.add(u64, first.?, second.?) catch error.UsageOverflow;
}

pub fn dupeSnapshotOwned(alloc: Allocator, source: Snapshot) !Snapshot {
    const models = try alloc.alloc(ModelAggregate, source.models.len);
    errdefer mem_utils.free(alloc, models);
    var copied_models: usize = 0;
    errdefer for (models[0..copied_models]) |*model| model.deinit(alloc);
    for (source.models, 0..) |model, index| {
        models[index] = try model.dupe(alloc);
        copied_models += 1;
    }

    const pending = try alloc.alloc(PendingGeneration, source.pending.len);
    errdefer mem_utils.free(alloc, pending);
    var copied_pending: usize = 0;
    errdefer for (pending[0..copied_pending]) |*generation| generation.deinit(alloc);
    for (source.pending, 0..) |generation, index| {
        pending[index] = try generation.dupe(alloc);
        copied_pending += 1;
    }

    const publication_backlog = try alloc.alloc(
        usage_report.GenerationFact,
        source.publication_backlog.len,
    );
    errdefer mem_utils.free(alloc, publication_backlog);
    var copied_publications: usize = 0;
    errdefer for (publication_backlog[0..copied_publications]) |*fact| {
        fact.deinit(alloc);
    };
    for (source.publication_backlog, 0..) |fact, index| {
        publication_backlog[index] = try fact.dupe(alloc);
        copied_publications += 1;
    }

    const incidents = try alloc.dupe(usage_report.Incident, source.incidents);
    errdefer mem_utils.free(alloc, incidents);

    return .{
        .billing = source.billing,
        .api_duration_complete = source.api_duration_complete,
        .wall_duration_complete = source.wall_duration_complete,
        .code_complete = source.code_complete,
        .next_sequence = source.next_sequence,
        .settled_through_sequence = source.settled_through_sequence,
        .api_duration_ms = source.api_duration_ms,
        .wall_duration_ms = source.wall_duration_ms,
        .total_cost = source.total_cost,
        .input_tokens = source.input_tokens,
        .output_tokens = source.output_tokens,
        .cache_read_tokens = source.cache_read_tokens,
        .cache_write_tokens = source.cache_write_tokens,
        .cache_coverage = source.cache_coverage,
        .reasoning_tokens = source.reasoning_tokens,
        .request_count = source.request_count,
        .billable_web_search_calls = source.billable_web_search_calls,
        .cost_estimated = source.cost_estimated,
        .lines_added = source.lines_added,
        .lines_removed = source.lines_removed,
        .models = models,
        .pending = pending,
        .publication_backlog = publication_backlog,
        .incidents = incidents,
        .origins = source.origins,
    };
}

fn canonicalExactGenerationId(
    provider: model_provider.ProviderId,
    external_id: []const u8,
    buffer: *[30]u8,
) ![]const u8 {
    try validateExternalGenerationId(external_id);
    var digest: [Sha256.digest_length]u8 = undefined;
    var hash = Sha256.init(.{});
    hash.update(provider.label());
    if (provider.configured.binding) |binding| hash.update(&binding);
    hash.update(&.{0});
    hash.update(external_id);
    hash.final(&digest);
    const encoded = std.fmt.bytesToHex(digest[0..13].*, .upper);
    @memcpy(buffer[0..4], "gen_");
    @memcpy(buffer[4..], &encoded);
    return buffer;
}

const exact_usage_origin = "exact/configured";

fn testTimestamp() i64 {
    return 100 * std.time.ms_per_day;
}

test "live context usage keeps the newest completed provider observation" {
    var usage = Usage.initFresh();
    defer usage.deinit(std.testing.allocator);

    usage.observeContextUsage(2, .{ .input_tokens = 30, .output_tokens = 7 });
    usage.observeContextUsage(1, .{ .input_tokens = 1, .output_tokens = 1 });
    const snapshot = usage.liveContextSnapshot().?;
    try std.testing.expectEqual(@as(u64, 37), snapshot.used);
    try std.testing.expectEqual(@as(?f64, 0), snapshot.complete_cost);
}

test "direct exact generation IDs are deterministic and provider scoped" {
    var first_buffer: [30]u8 = undefined;
    var replay_buffer: [30]u8 = undefined;
    var other_provider_buffer: [30]u8 = undefined;
    const first = try canonicalExactGenerationId(
        model_provider.ProviderId.named("local"),
        "response-shared-id",
        &first_buffer,
    );
    const replay = try canonicalExactGenerationId(
        model_provider.ProviderId.named("local"),
        "response-shared-id",
        &replay_buffer,
    );
    const other_provider = try canonicalExactGenerationId(
        model_provider.ProviderId.named("remote"),
        "response-shared-id",
        &other_provider_buffer,
    );

    try std.testing.expectEqualStrings(first, replay);
    try std.testing.expect(!std.mem.eql(u8, first, other_provider));
    try std.testing.expect(types.validGatewayGenerationId(first));
    try std.testing.expect(types.validGatewayGenerationId(other_provider));

    var invalid_buffer: [30]u8 = undefined;
    try std.testing.expectError(
        error.InvalidGenerationId,
        canonicalExactGenerationId(model_provider.ProviderId.named("local"), "", &invalid_buffer),
    );
    try std.testing.expectError(
        error.InvalidGenerationId,
        canonicalExactGenerationId(model_provider.ProviderId.named("remote"), "response\ninvalid", &invalid_buffer),
    );
}

fn validateGenerationId(id: []const u8) !void {
    if (!types.validGatewayGenerationId(id)) return error.InvalidGenerationId;
}

fn validateExternalGenerationId(id: []const u8) !void {
    if (id.len == 0 or id.len > max_identifier_bytes or !std.unicode.utf8ValidateSlice(id)) {
        return error.InvalidGenerationId;
    }
    for (id) |byte| if (std.ascii.isControl(byte)) return error.InvalidGenerationId;
}

fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > max_model_bytes) {
        return error.InvalidModel;
    }
    for (model) |char| {
        if (char < 0x21 or char > 0x7e) return error.InvalidModel;
    }
}

fn validateOrigin(origin: []const u8) !void {
    if (origin.len == 0 or origin.len > max_origin_bytes) {
        return error.InvalidGatewayOrigin;
    }
    for (origin) |char| {
        if (char < 0x21 or char > 0x7e) return error.InvalidGatewayOrigin;
    }
}

fn validateTeam(team: []const u8) !void {
    if (team.len == 0 or team.len > max_team_bytes) {
        return error.InvalidGatewayTeam;
    }
    for (team) |char| {
        if (char < 0x21 or char > 0x7e) return error.InvalidGatewayTeam;
    }
}

fn validateIdentifier(value: []const u8) !void {
    if (value.len == 0 or value.len > max_model_bytes or !std.unicode.utf8ValidateSlice(value)) {
        return error.InvalidCredentialIdentity;
    }
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidCredentialIdentity;
}

fn parseNonNegativeNumber(value: ?std.json.Value) !f64 {
    const actual = value orelse return error.InvalidGenerationRecord;
    const number: f64 = switch (actual) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch
            return error.InvalidGenerationRecord,
        else => return error.InvalidGenerationRecord,
    };
    if (!std.math.isFinite(number) or number < 0) return error.InvalidGenerationRecord;
    return number;
}

fn parseNonNegativeInteger(value: ?std.json.Value) !u64 {
    const actual = value orelse return error.InvalidGenerationRecord;
    return switch (actual) {
        .integer => |integer| if (integer >= 0)
            @as(u64, @intCast(integer))
        else
            error.InvalidGenerationRecord,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch
            error.InvalidGenerationRecord,
        else => error.InvalidGenerationRecord,
    };
}

fn parseOptionalNonNegativeInteger(value: ?std.json.Value) !?u64 {
    const actual = value orelse return null;
    if (actual == .null) return null;
    return try parseNonNegativeInteger(actual);
}

fn parseNonNegativeI64(value: ?std.json.Value) !i64 {
    const parsed = try parseNonNegativeInteger(value);
    return std.math.cast(i64, parsed) orelse error.InvalidGenerationRecord;
}

fn parseOptionalNonNegativeI64(value: ?std.json.Value) !?i64 {
    const actual = value orelse return null;
    if (actual == .null) return null;
    return try parseNonNegativeI64(actual);
}

fn parseCredentialSourceOptional(value: ?std.json.Value) !?types.CredentialSource {
    const actual = value orelse return error.InvalidUsageSnapshot;
    return switch (actual) {
        .null => null,
        .string => |text| types.parseRuntimeCredentialSource(text) orelse return error.InvalidUsageSnapshot,
        else => error.InvalidUsageSnapshot,
    };
}

fn parseCredentialIdentityOptional(value: ?std.json.Value) !?credential_authority.Identity {
    const actual = value orelse return error.InvalidUsageSnapshot;
    return switch (actual) {
        .null => null,
        .string => |hex| identity: {
            var bytes: [Sha256.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidUsageSnapshot;
            const canonical = std.fmt.bytesToHex(bytes, .lower);
            if (!std.mem.eql(u8, &canonical, hex)) return error.InvalidUsageSnapshot;
            break :identity credential_authority.Identity{ .bytes = bytes };
        },
        else => error.InvalidUsageSnapshot,
    };
}

fn parseOptionalOwnedString(alloc: Allocator, value: ?std.json.Value) !?[]u8 {
    const actual = value orelse return error.InvalidUsageSnapshot;
    return switch (actual) {
        .null => null,
        .string => |text| try mem_utils.dupe(alloc, text),
        else => error.InvalidUsageSnapshot,
    };
}

fn optionalCredentialIdentitiesEqual(
    first: ?credential_authority.Identity,
    second: ?credential_authority.Identity,
) bool {
    if (first == null or second == null) return first == null and second == null;
    return first.?.eql(second.?);
}

fn testGatewayUsageOutcome(
    generation_id: []const u8,
    immediate: bool,
) stream_provider.UsageOutcome {
    return if (immediate)
        .{ .exact = model_provider.ProviderId.named("local") }
    else
        .{ .deferred = testGatewayUsageReference(
            generation_id,
            "https://ai-gateway.vercel.sh",
        ) };
}

fn testGatewayUsageReference(
    generation_id: []const u8,
    scope: []const u8,
) stream_provider.DeferredUsageReference {
    return .{
        .provider = model_provider.ProviderId.named("local"),
        .generation_id = generation_id,
        .scope = scope,
        .credential_source = .configured,
        .credential_identity = credential_authority.derive(.configured),
    };
}

test "deferred usage preserves provider and credential authority across persistence" {
    const alloc = std.testing.allocator;
    for ([_]types.CredentialSource{ .configured, .host_managed }) |source| {
        var usage = Usage.initFresh();
        defer usage.deinit(alloc);
        usage.clock_ms = testTimestamp;
        const identity = credential_authority.derive(source);
        const observation = try InvocationObservation.begin(&usage, .general);
        try observation.complete(alloc, "provider/model", .{}, .{ .deferred = .{
            .provider = model_provider.ProviderId.named("local"),
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
            .scope = "https://ai-gateway.vercel.sh",
            .tenant = "team_1",
            .account_id = "acct_1",
            .credential_source = source,
            .credential_identity = identity,
        } }, null);

        var snapshot = try usage.snapshot(alloc);
        defer snapshot.deinit(alloc);
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeSnapshot(&encoded.writer, snapshot);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        var decoded = try parseSnapshotValue(alloc, parsed.value);
        defer decoded.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 1), decoded.pending.len);
        try std.testing.expectEqual(model_provider.ProviderId.named("local"), decoded.pending[0].provider);
        try std.testing.expectEqual(source, decoded.pending[0].credential_source.?);
        try std.testing.expect(decoded.pending[0].credential_identity.?.eql(identity));
        try std.testing.expectEqualStrings("team_1", decoded.pending[0].team.?);
        try std.testing.expectEqualStrings("acct_1", decoded.pending[0].account_id.?);
    }
}

test "durable incident publication retires profile recovery" {
    const alloc = std.testing.allocator;
    const CheckpointProbe = struct {
        calls: usize = 0,
        recovery_pending: bool = true,

        fn persist(raw: *anyopaque, snapshot: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.recovery_pending = needsProfileRecovery(snapshot);
        }
    };
    const PublicationProbe = struct {
        fail: bool = true,
        incidents: usize = 0,

        fn publish(
            raw: *anyopaque,
            event: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .incident => {},
                .pending, .generation => return,
            }
            if (self.fail) return error.InjectedPublicationFailure;
            self.incidents += 1;
        }
    };

    var checkpoint = CheckpointProbe{};
    var publication = PublicationProbe{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &checkpoint,
        .allocator = alloc,
        .persist = CheckpointProbe.persist,
    });
    usage.markBillingIncomplete();
    usage.configurePublicationSink(.{
        .context = &publication,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    var unresolved = try usage.snapshot(alloc);
    defer unresolved.deinit(alloc);
    try std.testing.expect(needsProfileRecovery(unresolved));
    try std.testing.expectEqual(@as(usize, 1), unresolved.incidents.len);

    usage.configurePublicationSink(null);
    publication.fail = false;
    usage.configurePublicationSink(.{
        .context = &publication,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    var durable = try usage.snapshot(alloc);
    defer durable.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, durable.billing);
    try std.testing.expectEqual(@as(usize, 0), durable.incidents.len);
    try std.testing.expect(!needsProfileRecovery(durable));
    try std.testing.expectEqual(@as(usize, 1), publication.incidents);
    try std.testing.expect(checkpoint.calls > 0);
    try std.testing.expect(!checkpoint.recovery_pending);
}

test "profile publication stops at an unavailable ledger lock and retries on the next flush" {
    const alloc = std.testing.allocator;
    const PublicationProbe = struct {
        unavailable: ?anyerror,
        calls: usize = 0,

        fn publish(
            raw: *anyopaque,
            _: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.unavailable) |err| return err;
        }
    };

    for ([_]anyerror{ error.UsageLockBusy, error.UsageLockAbandoned }) |unavailable| {
        var probe = PublicationProbe{ .unavailable = unavailable };
        var usage = Usage.initFresh();
        defer usage.deinit(alloc);
        for ([_][]const u8{
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        }) |id| {
            const sequence = try usage.reserveInvocation(.general);
            try usage.finishObservedInvocation(
                alloc,
                sequence,
                1,
                .observed_generation,
                id,
                "https://ai-gateway.vercel.sh",
                null,
            );
        }
        usage.markBillingIncomplete();
        const sink: ProfilePublicationSink = .{
            .context = &probe,
            .allocator = alloc,
            .publish = PublicationProbe.publish,
        };

        usage.configurePublicationSink(sink);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);

        usage.configurePublicationSink(null);
        probe.unavailable = null;
        probe.calls = 0;
        usage.configurePublicationSink(sink);
        try std.testing.expectEqual(@as(usize, 3), probe.calls);
    }
}

test "profile publication failure preserves session totals and retries backlog" {
    const alloc = std.testing.allocator;
    const PublicationProbe = struct {
        fail: bool = true,
        calls: usize = 0,

        fn publish(
            raw: *anyopaque,
            _: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.fail) return error.InjectedPublicationFailure;
        }
    };

    var probe = PublicationProbe{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });

    var failed = try usage.snapshot(alloc);
    defer failed.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, failed.billing);
    try std.testing.expectEqual(@as(u64, 12), failed.input_tokens + failed.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), failed.publication_backlog.len);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    probe.fail = false;
    usage.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });
    var retried = try usage.snapshot(alloc);
    defer retried.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), retried.publication_backlog.len);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
}

test "restored publication backlog settles the pending generation exactly" {
    const alloc = std.testing.allocator;
    const Checkpoint = struct {
        fn persist(_: *anyopaque, _: Snapshot) !void {}
    };
    const PublicationProbe = struct {
        fail_generation: bool = true,
        successful_generations: usize = 0,

        fn publish(
            raw: *anyopaque,
            event: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => {
                    if (self.fail_generation) return error.InjectedPublicationFailure;
                    self.successful_generations += 1;
                },
                .pending, .incident => {},
            }
        }
    };

    var checkpoint_context: u8 = 0;
    var probe = PublicationProbe{};
    var source = Usage.initFresh();
    defer source.deinit(alloc);
    source.configureCheckpointSink(.{
        .context = &checkpoint_context,
        .allocator = alloc,
        .persist = Checkpoint.persist,
    });
    source.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const sequence = try source.reserveInvocationDurably(.general);
    _ = try source.finishObservedInvocationDurably(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try source.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 2,
    });

    var saved = try source.snapshot(alloc);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, saved.billing);
    try std.testing.expectEqual(@as(usize, 1), saved.pending.len);
    try std.testing.expectEqual(@as(usize, 1), saved.publication_backlog.len);
    try std.testing.expectEqual(@as(u64, 0), saved.input_tokens);
    source.configurePublicationSink(null);

    probe.fail_generation = false;
    var resumed = Usage.initFresh();
    defer resumed.deinit(alloc);
    resumed.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });
    try resumed.restore(alloc, saved, 1);

    var settled = try resumed.snapshot(alloc);
    defer settled.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, settled.billing);
    try std.testing.expectEqual(@as(usize, 0), settled.pending.len);
    try std.testing.expectEqual(@as(usize, 0), settled.publication_backlog.len);
    try std.testing.expectEqual(@as(u64, 10), settled.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), settled.output_tokens);
    try std.testing.expectEqual(@as(u64, 2), settled.billable_web_search_calls);
    try std.testing.expectEqual(@as(usize, 1), probe.successful_generations);
}

test "no-checkpoint usage drains a transient publication failure" {
    const alloc = std.testing.allocator;
    const PublicationProbe = struct {
        generation_failures: usize = 1,
        successful_generations: usize = 0,
        published_search_calls: u64 = 0,

        fn publish(
            raw: *anyopaque,
            event: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => |fact| {
                    if (self.generation_failures > 0) {
                        self.generation_failures -= 1;
                        return error.InjectedPublicationFailure;
                    }
                    self.successful_generations += 1;
                    self.published_search_calls = fact.billable_web_search_calls;
                },
                .pending, .incident => {},
            }
        }
    };

    var probe = PublicationProbe{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const sequence = try usage.reserveInvocationDurably(.general);
    _ = try usage.finishObservedInvocationDurably(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 3,
    });

    var settled = try usage.snapshot(alloc);
    defer settled.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, settled.billing);
    try std.testing.expectEqual(@as(usize, 0), settled.pending.len);
    try std.testing.expectEqual(@as(usize, 0), settled.publication_backlog.len);
    try std.testing.expectEqual(@as(usize, 1), probe.successful_generations);
    try std.testing.expectEqual(@as(u64, 3), probe.published_search_calls);
}

test "missing profile publication sink keeps the durable pending bridge" {
    const alloc = std.testing.allocator;
    const Checkpoint = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };

    var checkpoint = Checkpoint{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &checkpoint,
        .allocator = alloc,
        .persist = Checkpoint.persist,
    });

    const sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 1), snapshot.pending.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.publication_backlog.len);
    try std.testing.expectEqual(@as(u64, 0), snapshot.input_tokens);
    try std.testing.expectEqualStrings(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        snapshot.publication_backlog[0].id,
    );
    try std.testing.expectEqual(@as(usize, 1), checkpoint.calls);
}

test "usage snapshot parsing releases every partial allocation" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const resolved_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        resolved_sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 0.1,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });
    const pending_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        pending_sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        "https://ai-gateway.vercel.sh",
        "team_1",
    );

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();

    var probe = std.testing.FailingAllocator.init(alloc, .{});
    var decoded = try parseSnapshotValue(probe.allocator(), parsed.value);
    decoded.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        if (parseSnapshotValue(failing.allocator(), parsed.value)) |value| {
            var owned = value;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "fresh usage aggregates authoritative generations in invocation order" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const first_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        first_sequence,
        125,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        "team_1",
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 0.00123,
        .input_tokens = 100,
        .output_tokens = 50,
        .cache_read_tokens = 20,
        .cache_write_tokens = 10,
        .billable_web_search_calls = 1,
    });

    const second_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        second_sequence,
        75,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        "https://ai-gateway.vercel.sh",
        "team_1",
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        .model = "openai/gpt-5.5",
        .total_cost = 0.004,
        .input_tokens = 200,
        .output_tokens = 25,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectApproxEqAbs(@as(f64, 0.00523), snapshot.total_cost, 1e-12);
    try std.testing.expectEqual(@as(u64, 200), snapshot.api_duration_ms);
    try std.testing.expectEqual(@as(u64, 300), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 75), snapshot.output_tokens);
    try std.testing.expectEqual(@as(u64, 20), snapshot.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 10), snapshot.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 1), snapshot.billable_web_search_calls);
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.8", snapshot.models[0].model);
    try std.testing.expectEqual(first_sequence, snapshot.models[0].first_sequence);
    try std.testing.expectEqualStrings("openai/gpt-5.5", snapshot.models[1].model);
    try std.testing.expectEqual(second_sequence, snapshot.models[1].first_sequence);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);

    snapshot.input_tokens += 1;
    try std.testing.expectError(error.InvalidUsageSnapshot, validateSnapshot(snapshot));
    snapshot.input_tokens -= 1;
    snapshot.total_cost += 1;
    try std.testing.expectError(error.InvalidUsageSnapshot, validateSnapshot(snapshot));
}

fn thinUsageForTest(alloc: Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc,
        \\{"billing":"complete","api_duration_complete":true,"wall_duration_complete":true,"code_complete":true,"next_sequence":2,"settled_through_sequence":1,
        \\"api_duration_ms":10,"wall_duration_ms":20,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0,"lines_added":0,"lines_removed":0,
        \\"models":[{"model":"test/model","first_sequence":1,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0}],"pending":[]}
    , .{});
}

test "thin usage snapshot parsing rejects malformed accounting" {
    const alloc = std.testing.allocator;
    var parsed = try thinUsageForTest(alloc);
    defer parsed.deinit();
    var valid = try parseSnapshotValue(alloc, parsed.value);
    valid.deinit(alloc);

    const cases = [_]struct {
        field: []const u8,
        value: std.json.Value,
        want: error{ InvalidGenerationRecord, InvalidUsageSnapshot },
    }{
        .{ .field = "total_cost", .value = .{ .float = -1 }, .want = error.InvalidGenerationRecord },
        .{ .field = "total_cost", .value = .{ .float = std.math.inf(f64) }, .want = error.InvalidGenerationRecord },
        .{ .field = "input_tokens", .value = .{ .integer = 9 }, .want = error.InvalidUsageSnapshot },
        .{ .field = "next_sequence", .value = .{ .integer = 0 }, .want = error.InvalidUsageSnapshot },
    };
    for (cases) |case| {
        const field = parsed.value.object.getPtr(case.field).?;
        const saved = field.*;
        field.* = case.value;
        try std.testing.expectError(case.want, parseSnapshotValue(alloc, parsed.value));
        field.* = saved;
    }

    const model = &parsed.value.object.getPtr("models").?.array.items[0];
    model.object.getPtr("first_sequence").?.* = .{ .integer = 0 };
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, parsed.value));
    model.object.getPtr("first_sequence").?.* = .{ .integer = 1 };

    // A model row cannot read more cached tokens than it was given.
    parsed.value.object.getPtr("cache_read_tokens").?.* = .{ .integer = 11 };
    model.object.getPtr("cache_read_tokens").?.* = .{ .integer = 11 };
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, parsed.value));
    parsed.value.object.getPtr("cache_read_tokens").?.* = .{ .integer = 2 };
    model.object.getPtr("cache_read_tokens").?.* = .{ .integer = 2 };

    // A duplicated model row is rejected even when the totals are doubled to match.
    const models = parsed.value.object.getPtr("models").?;
    try models.array.append(models.array.items[0]);
    const totals = [_]struct { field: []const u8, original: i64, doubled: i64 }{
        .{ .field = "total_cost", .original = 1, .doubled = 2 },
        .{ .field = "input_tokens", .original = 10, .doubled = 20 },
        .{ .field = "output_tokens", .original = 3, .doubled = 6 },
        .{ .field = "cache_read_tokens", .original = 2, .doubled = 4 },
    };
    for (totals) |field| parsed.value.object.getPtr(field.field).?.* = .{ .integer = field.doubled };
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, parsed.value));
    models.array.items.len = 1;
    for (totals) |field| parsed.value.object.getPtr(field.field).?.* = .{ .integer = field.original };

    // A pending entry that names no provider has no lookup route.
    var pending = try std.json.parseFromSlice(std.json.Value, alloc, "[{\"id\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"sequence\":1,\"origin\":\"https://ai-gateway.vercel.sh\",\"team\":null}]", .{});
    defer pending.deinit();
    const pending_field = parsed.value.object.getPtr("pending").?;
    const old_pending = pending_field.*;
    pending_field.* = pending.value;
    parsed.value.object.getPtr("billing").?.* = .{ .string = "pending" };
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, parsed.value));
    pending_field.* = old_pending;
    parsed.value.object.getPtr("billing").?.* = .{ .string = "complete" };

    try parsed.value.object.put(parsed.arena.allocator(), "unknown", .null);
    try std.testing.expectError(error.InvalidGenerationRecord, parseSnapshotValue(alloc, parsed.value));
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, .null));
}

test "usage deduplicates terminal and generation callbacks" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        sequence,
        10,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.finishObservedInvocation(
        alloc,
        sequence,
        10,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    const record = GenerationRecord{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 1.5,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 3,
        .cache_write_tokens = 1,
        .billable_web_search_calls = 0,
    };
    try usage.applyGeneration(alloc, .general, record);
    try usage.applyGeneration(alloc, .general, record);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 10), snapshot.api_duration_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), snapshot.total_cost, 1e-12);
    try std.testing.expectEqual(@as(u64, 10), snapshot.input_tokens);
    try std.testing.expectEqual(@as(usize, 1), snapshot.models.len);
}

test "model aggregates remain ordered by invocation when reconciliation finishes out of order" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const first_sequence = try usage.reserveInvocation(.general);
    const second_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        first_sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.finishObservedInvocation(
        alloc,
        second_sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        "https://ai-gateway.vercel.sh",
        null,
    );

    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        .model = "openai/gpt-5.5",
        .total_cost = 1,
        .input_tokens = 1,
        .output_tokens = 1,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 1,
        .input_tokens = 1,
        .output_tokens = 1,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.8", snapshot.models[0].model);
    try std.testing.expectEqualStrings("openai/gpt-5.5", snapshot.models[1].model);
}

test "active invocation does not render partial usage as complete" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const sequence = try usage.reserveInvocation(.general);
    var active = try usage.snapshot(alloc);
    defer active.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, active.billing);
    try std.testing.expect(!active.api_duration_complete);

    usage.finishInvocation(sequence, 10, .unbilled);
    var finished = try usage.snapshot(alloc);
    defer finished.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, finished.billing);
    try std.testing.expect(finished.api_duration_complete);
}

test "active invocation dominates separate pending and publication state" {
    const alloc = std.testing.allocator;
    const Checkpoint = struct {
        fn persist(_: *anyopaque, _: Snapshot) !void {}
    };
    var checkpoint_context: u8 = 0;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const active_sequence = try usage.reserveInvocation(.general);
    const observed_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        observed_sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );

    var pending = try usage.snapshot(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, pending.billing);
    try std.testing.expectEqual(@as(u64, 0), pending.settled_through_sequence);
    try std.testing.expectEqual(@as(usize, 1), pending.pending.len);

    usage.configureCheckpointSink(.{
        .context = &checkpoint_context,
        .allocator = alloc,
        .persist = Checkpoint.persist,
    });
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });

    var backlogged = try usage.snapshot(alloc);
    defer backlogged.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, backlogged.billing);
    try std.testing.expectEqual(@as(u64, 0), backlogged.settled_through_sequence);
    try std.testing.expectEqual(@as(usize, 1), backlogged.pending.len);
    try std.testing.expectEqual(
        @as(usize, 1),
        backlogged.publication_backlog.len,
    );

    usage.finishInvocation(active_sequence, 1, .unbilled);
    var settled = try usage.snapshot(alloc);
    defer settled.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, settled.billing);
    try std.testing.expectEqual(@as(u64, 2), settled.settled_through_sequence);
}

test "active invocation capacity fails before provider admission" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    var observations: [max_active_invocations]InvocationObservation = undefined;

    for (&observations) |*observation| {
        observation.* = try InvocationObservation.begin(&usage, .general);
    }
    try std.testing.expectError(
        error.UsageCapacityExceeded,
        InvocationObservation.begin(&usage, .general),
    );

    try observations[0].fail(.unbilled);
    const replacement = try InvocationObservation.begin(&usage, .general);
    for (observations[1..]) |observation| try observation.fail(.unbilled);
    try replacement.fail(.unbilled);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
}

test "generation allocation failure marks billing incomplete before snapshot" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    const sequence = try usage.reserveInvocation(.general);
    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );

    try std.testing.expectError(
        error.OutOfMemory,
        usage.finishObservedInvocation(
            failing.allocator(),
            sequence,
            1,
            .observed_generation,
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
            "https://ai-gateway.vercel.sh",
            null,
        ),
    );
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);
}

test "rejected observed generation settles without publishing its identity or billing" {
    const alloc = std.testing.allocator;
    const rejected_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV";
    const PublicationProbe = struct {
        rejected_id: []const u8,
        pending: usize = 0,
        generations: usize = 0,
        incidents: usize = 0,

        fn publish(raw: *anyopaque, event: usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .pending => |marker| {
                    if (std.mem.eql(u8, marker.id, self.rejected_id)) self.pending += 1;
                },
                .generation => |fact| {
                    if (std.mem.eql(u8, fact.id, self.rejected_id)) self.generations += 1;
                },
                .incident => self.incidents += 1,
            }
        }
    };

    var probe = PublicationProbe{ .rejected_id = rejected_id };
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(
        alloc,
        "provider/model",
        .{
            .generation_id = rejected_id,
            .generation_metadata_invalid = true,
            .billing = .{
                .created_at_ms = 1,
                .model = "provider/model",
                .total_cost = 0.25,
                .input_tokens = 10,
                .output_tokens = 2,
                .cache_read_tokens = 1,
                .cache_write_tokens = 0,
                .reasoning_tokens = 1,
                .billable_web_search_calls = 0,
            },
        },
        .{ .exact = model_provider.ProviderId.named("local") },
        null,
    );

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);
    try std.testing.expectEqual(@as(u64, 0), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), snapshot.output_tokens);
    try std.testing.expectEqual(@as(f64, 0), snapshot.total_cost);
    try std.testing.expectEqual(@as(usize, 0), probe.pending);
    try std.testing.expectEqual(@as(usize, 0), probe.generations);
    try std.testing.expectEqual(@as(usize, 1), probe.incidents);
}

test "concurrent invocation completion and snapshots stay internally consistent" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    var start = std.atomic.Value(bool).init(false);
    var reservation_failed = std.atomic.Value(bool).init(false);
    const Context = struct {
        ledger: *Usage,
        gate: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),

        fn run(ctx: *@This()) void {
            while (!ctx.gate.load(.seq_cst)) std.atomic.spinLoopHint();
            const sequence = ctx.ledger.reserveInvocation(.general) catch {
                ctx.failed.store(true, .seq_cst);
                return;
            };
            ctx.ledger.finishInvocation(sequence, 1, .unbilled);
        }
    };
    var contexts: [8]Context = undefined;
    var threads: [contexts.len]std.Thread = undefined;
    for (&contexts, &threads) |*context, *thread| {
        context.* = .{
            .ledger = &usage,
            .gate = &start,
            .failed = &reservation_failed,
        };
        thread.* = try io_mod.spawnThread(.{}, Context.run, .{context});
    }

    start.store(true, .seq_cst);
    for (0..8) |_| {
        var current = try usage.snapshot(alloc);
        defer current.deinit(alloc);
        if (current.billing == .complete) {
            try std.testing.expect(current.api_duration_complete);
        }
    }
    for (threads) |thread| thread.join();
    try std.testing.expect(!reservation_failed.load(.seq_cst));

    var finished = try usage.snapshot(alloc);
    defer finished.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, finished.billing);
    try std.testing.expect(finished.api_duration_complete);
    try std.testing.expectEqual(@as(u64, contexts.len), finished.api_duration_ms);
}

test "pending and ambiguous generation states remain honest" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const pending_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        pending_sequence,
        8,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );

    var pending = try usage.snapshot(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, pending.billing);
    try std.testing.expectEqual(@as(usize, 1), pending.pending.len);

    const ambiguous_sequence = try usage.reserveInvocation(.general);
    usage.finishInvocation(ambiguous_sequence, 12, .ambiguous_delivery);

    var incomplete = try usage.snapshot(alloc);
    defer incomplete.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, incomplete.billing);
    try std.testing.expectEqual(@as(u64, 20), incomplete.api_duration_ms);
}

test "successful response without generation identity marks billing incomplete" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(
        alloc,
        "provider/model",
        .{},
        .{ .unavailable = .possibly_billed },
        null,
    );

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);
}

test "catalog cost estimate prices cache tokens and falls back to the input price" {
    const usage: types.Usage = .{
        .input_tokens = 1_000_000,
        .output_tokens = 500_000,
        .cache_read_tokens = 200_000,
        .cache_write_tokens = 100_000,
    };
    const priced = estimateCost(usage, .{ .input = 2, .output = 8, .cache_read = 0.5, .cache_write = 4 }).?;
    // 700k uncached * 2 + 200k * 0.5 + 100k * 4 + 500k * 8, per million.
    try std.testing.expectApproxEqAbs(@as(f64, 1.4 + 0.1 + 0.4 + 4.0), priced, 1e-12);

    const fallback = estimateCost(usage, .{ .input = 2, .output = 8 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2.0 + 4.0), fallback, 1e-12);

    try std.testing.expect(estimateCost(usage, .{}) == null);
    try std.testing.expect(estimateCost(.{}, .{ .input = 2, .output = 8 }) == null);
    try std.testing.expect(estimateCost(.{ .input_tokens = 0, .output_tokens = 0 }, .{ .input = 2 }) == null);
}

test "priced completions publish estimated costs without duplicate token accounting" {
    const alloc = std.testing.allocator;
    const PublicationProbe = struct {
        estimated_facts: usize = 0,

        fn publish(raw: *anyopaque, event: usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => |fact| if (fact.estimated) {
                    self.estimated_facts += 1;
                },
                .pending, .incident => {},
            }
        }
    };
    var probe = PublicationProbe{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    // Hosts with a durable checkpoint publish settled generations to the
    // profile ledger, which is what `reirin usage` reads.
    const CheckpointProbe = struct {
        fn persist(_: *anyopaque, _: Snapshot) !void {}
    };
    var checkpoint_context: u8 = 0;
    usage.configureCheckpointSink(.{ .context = &checkpoint_context, .allocator = alloc, .persist = CheckpointProbe.persist });
    usage.configurePublicationSink(.{ .context = &probe, .allocator = alloc, .publish = PublicationProbe.publish });

    const tokens: types.ModelCompletion = .{
        .generation_id = "resp_1",
        .usage = .{ .input_tokens = 1000, .output_tokens = 100, .cache_read_tokens = 400 },
    };
    const priced = try InvocationObservation.begin(&usage, .general);
    try priced.complete(alloc, "gpt-test", tokens, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 10, .cache_read = 0.1 });
    try priced.complete(alloc, "gpt-test", tokens, .{ .unavailable = .possibly_billed }, null);
    // A response without an identity still settles under a fresh random ID.
    const anonymous = try InvocationObservation.begin(&usage, .general);
    try anonymous.complete(alloc, "gpt-test", .{ .usage = tokens.usage }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 10, .cache_read = 0.1 });

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, snapshot.billing);
    try std.testing.expect(snapshot.cost_estimated);
    try std.testing.expectEqual(@as(usize, 1), snapshot.models.len);
    try std.testing.expectEqualStrings("gpt-test", snapshot.models[0].model);
    try std.testing.expect(snapshot.models[0].cost_estimated);
    // (600 * 1 + 400 * 0.1 + 100 * 10) / 1e6 per request.
    try std.testing.expectApproxEqAbs(@as(f64, 2 * 0.00164), snapshot.total_cost, 1e-15);
    try std.testing.expectEqual(@as(u64, 2000), snapshot.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), snapshot.request_count);
    try std.testing.expectEqual(@as(usize, 2), probe.estimated_facts);

    var report = try usage.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expect(report.totals.?.cost_estimated);
    try std.testing.expect(report.models[0].totals.cost_estimated);
}

test "unpriced completions durably retain measured cache tokens and unknown costs once" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        saved: ?Snapshot = null,
        facts: usize = 0,
        incidents: usize = 0,

        fn persist(raw: *anyopaque, snapshot: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try validateSnapshot(snapshot);
            const copied = try dupeSnapshotOwned(std.testing.allocator, snapshot);
            if (self.saved) |*saved| saved.deinit(std.testing.allocator);
            self.saved = copied;
        }

        fn publish(raw: *anyopaque, event: usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => |fact| {
                    try std.testing.expectEqual(@as(?f64, null), fact.total_cost);
                    try std.testing.expect(!fact.estimated);
                    try std.testing.expectEqualStrings("provider/unpriced", fact.model);
                    try std.testing.expectEqual(@as(u64, 640), fact.cache_read_tokens);
                    try std.testing.expectEqual(@as(u64, 128), fact.cache_write_tokens);
                    self.facts += 1;
                },
                .incident => |incident| {
                    try std.testing.expectEqual(usage_report.Completeness.incomplete, incident.completeness);
                    self.incidents += 1;
                },
                .pending => {},
            }
        }
    };
    var capture = Capture{};
    defer if (capture.saved) |*saved| saved.deinit(alloc);
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;
    usage.configureCheckpointSink(.{ .context = &capture, .allocator = alloc, .persist = Capture.persist });
    usage.configurePublicationSink(.{ .context = &capture, .allocator = alloc, .publish = Capture.publish });
    const completion: types.ModelCompletion = .{
        .usage = .{ .input_tokens = 1000, .output_tokens = 100, .cache_read_tokens = 640, .cache_write_tokens = 128, .reasoning_tokens = 25 },
    };
    for ([_]?TokenPrice{ .{}, null }) |price| {
        const observation = try InvocationObservation.begin(&usage, .general);
        try observation.complete(alloc, "provider/unpriced", completion, .{ .unavailable = .possibly_billed }, price);
        try observation.complete(alloc, "provider/unpriced", completion, .{ .unavailable = .possibly_billed }, price);
        // A later callback with a price must not settle this request twice.
        try observation.complete(alloc, "provider/unpriced", completion, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 10 });
    }
    try std.testing.expectEqual(@as(usize, 2), capture.facts);
    try std.testing.expectEqual(@as(usize, 2), capture.incidents);
    const saved = capture.saved.?;
    try std.testing.expectEqual(Availability.incomplete, saved.billing);
    try std.testing.expectEqual(@as(f64, 0), saved.total_cost);
    try std.testing.expect(!saved.cost_estimated);
    try std.testing.expectEqual(@as(u64, 2000), saved.input_tokens);
    try std.testing.expectEqual(@as(u64, 200), saved.output_tokens);
    try std.testing.expectEqual(@as(u64, 1280), saved.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 256), saved.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 50), saved.reasoning_tokens);
    try std.testing.expectEqual(@as(?u64, 2), saved.request_count);
    try std.testing.expectEqual(@as(usize, 0), saved.pending.len);
    try std.testing.expectEqual(@as(usize, 0), saved.publication_backlog.len);
    try std.testing.expectEqual(@as(usize, 1), saved.models.len);
    try std.testing.expectEqualStrings("provider/unpriced", saved.models[0].model);
    try std.testing.expectEqual(saved.input_tokens, saved.models[0].input_tokens);
    try std.testing.expectEqual(saved.output_tokens, saved.models[0].output_tokens);
    try std.testing.expectEqual(saved.cache_read_tokens, saved.models[0].cache_read_tokens);
    try std.testing.expectEqual(saved.cache_write_tokens, saved.models[0].cache_write_tokens);
    try std.testing.expectEqual(saved.reasoning_tokens, saved.models[0].reasoning_tokens);
    try std.testing.expectEqual(saved.request_count, saved.models[0].request_count);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, saved);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    var report = try restored.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expectEqual(usage_report.Completeness.incomplete, report.completeness);
    try std.testing.expectEqual(@as(u64, 2200), report.totals.?.total_tokens);
    try std.testing.expectEqual(saved.input_tokens, report.totals.?.input_tokens);
    try std.testing.expectEqual(saved.output_tokens, report.totals.?.output_tokens);
    try std.testing.expectEqual(saved.cache_read_tokens, report.totals.?.cache_read_tokens);
    try std.testing.expectEqual(saved.cache_write_tokens, report.totals.?.cache_write_tokens);
    try std.testing.expectEqual(saved.reasoning_tokens, report.totals.?.reasoning_tokens);
    try std.testing.expectEqual(saved.request_count, report.totals.?.request_count);
    try std.testing.expectEqual(@as(f64, 0), report.totals.?.total_cost);
    try std.testing.expectEqual(report.totals.?, report.models[0].totals);
}

test "unpriced publication backlog restores measured cache tokens once" {
    const alloc = std.testing.allocator;
    const Probe = struct {
        generations: usize = 0,
        fn persist(_: *anyopaque, snapshot: Snapshot) !void {
            try validateSnapshot(snapshot);
        }
        fn publish(raw: *anyopaque, event: usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .generation) {
                try std.testing.expectEqual(@as(?f64, null), event.generation.total_cost);
                self.generations += 1;
            }
        }
    };
    var probe = Probe{};
    const checkpoint: UsageCheckpointSink = .{ .context = &probe, .allocator = alloc, .persist = Probe.persist };
    const publication: ProfilePublicationSink = .{ .context = &probe, .allocator = alloc, .publish = Probe.publish };
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;
    usage.configureCheckpointSink(checkpoint);
    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(alloc, "provider/unpriced", .{
        .usage = .{ .input_tokens = 1000, .output_tokens = 100, .cache_read_tokens = 640, .cache_write_tokens = 128, .reasoning_tokens = 25 },
    }, .{ .unavailable = .possibly_billed }, null);
    var pending = try usage.snapshot(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, pending.billing);
    try std.testing.expectEqual(@as(usize, 1), pending.incidents.len);
    try std.testing.expectEqual(@as(usize, 1), pending.pending.len);
    try std.testing.expectEqual(@as(usize, 1), pending.publication_backlog.len);
    try std.testing.expectEqual(@as(?f64, null), pending.publication_backlog[0].total_cost);
    try std.testing.expectEqual(@as(u64, 640), pending.publication_backlog[0].cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 128), pending.publication_backlog[0].cache_write_tokens);
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, pending);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    restored.configureCheckpointSink(checkpoint);
    restored.configurePublicationSink(publication);
    restored.configurePublicationSink(publication);
    try std.testing.expectEqual(@as(usize, 1), probe.generations);
    var report = try restored.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expectEqual(usage_report.Completeness.incomplete, report.completeness);
    try std.testing.expectEqual(@as(u64, 1100), report.totals.?.total_tokens);
    try std.testing.expectEqual(@as(u64, 640), report.totals.?.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 128), report.totals.?.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 25), report.totals.?.reasoning_tokens);
    try std.testing.expectEqual(@as(?u64, 1), report.totals.?.request_count);
    try std.testing.expectEqual(report.totals.?, report.models[0].totals);
}

test "thin snapshots settle pending calls without inventing origin history" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;
    for ([_]FeatureOrigin{ .general, .architecture }) |origin| {
        const observation = try InvocationObservation.begin(&usage, origin);
        try observation.complete(alloc, "provider/model", .{
            .usage = .{ .input_tokens = 100, .output_tokens = 20 },
        }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 2 });
    }
    const sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(alloc, sequence, 0, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", "https://ai-gateway.vercel.sh", null);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), decoded.origins.get(.general).invocation_count);
    try std.testing.expectEqual(@as(u64, 0), decoded.origins.get(.general).settled.input_tokens);
    try std.testing.expect(!decoded.origins.get(.general).costComplete());

    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    try restored.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 5,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });
    var settled = try restored.snapshot(alloc);
    defer settled.deinit(alloc);
    try validateSnapshot(settled);
    try std.testing.expectEqual(@as(u64, 210), settled.input_tokens);
    try std.testing.expectEqual(@as(u64, 45), settled.output_tokens);
    try std.testing.expectEqual(@as(u64, 10), restored.originUsage(.general).settled.input_tokens);
    try std.testing.expect(!restored.originUsage(.general).costComplete());
}

test "planner usage aggregates independently and survives rich snapshot restoration" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;
    const general = try InvocationObservation.begin(&usage, .general);
    try general.complete(alloc, "provider/model", .{
        .usage = .{ .input_tokens = 100, .output_tokens = 20 },
    }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 2 });
    const architecture = try InvocationObservation.begin(&usage, .architecture);
    try architecture.complete(alloc, "provider/model", .{
        .usage = .{ .input_tokens = 50, .output_tokens = 10 },
    }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 2 });
    const planner = try InvocationObservation.begin(&usage, .planner);
    try std.testing.expect(!usage.originUsage(.planner).costComplete());
    try planner.complete(alloc, "provider/model", .{
        .usage = .{ .input_tokens = 1000, .output_tokens = 100, .cache_read_tokens = 600 },
    }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 2, .cache_read = 0.5 });
    const unbilled = try usage.reserveInvocation(.planner);
    usage.finishInvocation(unbilled, 0, .unbilled);

    const planner_usage = usage.originUsage(.planner);
    try std.testing.expectEqual(@as(u64, 2), planner_usage.invocation_count);
    try std.testing.expectEqual(@as(u64, 1), planner_usage.unbilled_count);
    try std.testing.expectEqual(@as(u64, 1100), (try planner_usage.totals()).total_tokens);
    try std.testing.expectEqual(@as(u64, 600), planner_usage.settled.cache_read_tokens);
    try std.testing.expect(planner_usage.costComplete());
    try std.testing.expect(planner_usage.settled.cost_estimated);
    try std.testing.expectEqual(@as(u64, 120), (try usage.originUsage(.general).totals()).total_tokens);
    try std.testing.expectEqual(@as(u64, 60), (try usage.originUsage(.architecture).totals()).total_tokens);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1150), snapshot.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), snapshot.request_count);
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("architecture") == null);
    try std.testing.expect(parsed.value.object.get("origins").?.object.contains("planner"));
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    try std.testing.expectEqualDeep(planner_usage, restored.originUsage(.planner));
    var report = try restored.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expectEqualDeep(planner_usage, report.origins.get(.planner));
    try std.testing.expectEqual(@as(u64, 1280), report.totals.?.total_tokens);

    const ambiguous = try restored.reserveInvocation(.planner);
    restored.finishInvocation(ambiguous, 0, .ambiguous_delivery);
    try std.testing.expect(!restored.originUsage(.planner).costComplete());
    try std.testing.expect(restored.originUsage(.architecture).costComplete());
    try std.testing.expect(restored.originUsage(.general).costComplete());
    restored.resetFresh(alloc);
    try std.testing.expect(!restored.originUsage(.planner).hasUsage());
}

test "comic usage remains distinct across ledger persistence and report snapshots" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;
    const comic = try InvocationObservation.begin(&usage, .comic);
    try comic.complete(alloc, "provider/comic", .{
        .usage = .{ .input_tokens = 8, .output_tokens = 2 },
    }, .{ .unavailable = .possibly_billed }, .{ .input = 1, .output = 2 });
    const cancelled = try InvocationObservation.begin(&usage, .comic);
    try cancelled.fail(.unbilled);
    const comic_usage = usage.originUsage(.comic);
    try std.testing.expectEqual(@as(u64, 2), comic_usage.invocation_count);
    try std.testing.expectEqual(@as(u64, 1), comic_usage.unbilled_count);
    try std.testing.expectEqual(@as(u64, 10), (try comic_usage.totals()).total_tokens);
    try std.testing.expect(comic_usage.costComplete());
    try std.testing.expect(!usage.originUsage(.dream).hasUsage());
    try std.testing.expect(!usage.originUsage(.general).hasUsage());

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("origins").?.object.contains("comic"));
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    try std.testing.expectEqualDeep(comic_usage, restored.originUsage(.comic));
    var report = try restored.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expectEqualDeep(comic_usage, report.origins.get(.comic));
    try std.testing.expectEqual(@as(u64, 10), report.totals.?.total_tokens);
    try std.testing.expect(!report.origins.get(.dream).hasUsage());
    try std.testing.expect(!report.origins.get(.general).hasUsage());
}

test "estimated exact and unpriced measurements aggregate and survive persistence" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.clock_ms = testTimestamp;

    const exact = try InvocationObservation.begin(&usage, .general);
    try exact.complete(alloc, "provider/exact", .{
        .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .billing = .{
            .created_at_ms = 100,
            .model = "provider/exact",
            .total_cost = 0.25,
            .input_tokens = 10,
            .output_tokens = 5,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = 0,
            .billable_web_search_calls = 0,
        },
    }, testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", true), null);
    const estimated = try InvocationObservation.begin(&usage, .general);
    try estimated.complete(
        alloc,
        "provider/estimated",
        .{ .generation_id = "resp_2", .usage = .{ .input_tokens = 1_000_000, .output_tokens = 0 } },
        .{ .unavailable = .possibly_billed },
        .{ .input = 0.5 },
    );
    const unpriced = try InvocationObservation.begin(&usage, .general);
    try unpriced.complete(alloc, "provider/exact", .{
        .usage = .{ .input_tokens = 1000, .output_tokens = 100, .cache_read_tokens = 640, .cache_write_tokens = 128, .reasoning_tokens = 25 },
    }, .{ .unavailable = .possibly_billed }, null);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try validateSnapshot(snapshot);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 1), snapshot.incidents.len);
    try std.testing.expectEqual(@as(u64, 1_001_010), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 105), snapshot.output_tokens);
    try std.testing.expectEqual(@as(u64, 640), snapshot.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 128), snapshot.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 3), snapshot.request_count);
    try std.testing.expectEqual(@as(u64, 1010), snapshot.models[0].input_tokens);
    try std.testing.expectEqual(@as(u64, 105), snapshot.models[0].output_tokens);
    try std.testing.expectEqual(@as(u64, 640), snapshot.models[0].cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 128), snapshot.models[0].cache_write_tokens);
    try std.testing.expectEqual(@as(f64, 0.25), snapshot.models[0].total_cost);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), snapshot.total_cost, 1e-12);
    try std.testing.expect(snapshot.cost_estimated);
    try std.testing.expect(!snapshot.models[0].cost_estimated);
    try std.testing.expect(snapshot.models[1].cost_estimated);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    try std.testing.expect(decoded.cost_estimated);
    try std.testing.expect(!decoded.models[0].cost_estimated);
    try std.testing.expect(decoded.models[1].cost_estimated);

    var restored = Usage.initFresh();
    defer restored.deinit(alloc);
    restored.clock_ms = testTimestamp;
    try restored.restore(alloc, decoded, testTimestamp());
    var report = try restored.reportSnapshot(alloc);
    defer report.deinit(alloc);
    try std.testing.expectEqual(usage_report.Completeness.incomplete, report.completeness);
    try std.testing.expectEqual(@as(u64, 1_001_115), report.totals.?.total_tokens);
    try std.testing.expectEqual(snapshot.input_tokens, report.totals.?.input_tokens);
    try std.testing.expectEqual(snapshot.output_tokens, report.totals.?.output_tokens);
    try std.testing.expectEqual(snapshot.cache_read_tokens, report.totals.?.cache_read_tokens);
    try std.testing.expectEqual(snapshot.cache_write_tokens, report.totals.?.cache_write_tokens);
    try std.testing.expectEqual(snapshot.request_count, report.totals.?.request_count);
    try std.testing.expect(report.totals.?.cost_estimated);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), report.totals.?.total_cost, 1e-12);
}

test "duplicate Gateway terminal callback does not republish inline billing" {
    const alloc = std.testing.allocator;
    const CheckpointProbe = struct {
        fn persist(_: *anyopaque, _: Snapshot) !void {}
    };
    const PublicationProbe = struct {
        generations: usize = 0,

        fn publish(raw: *anyopaque, event: usage_report.ProfileEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => self.generations += 1,
                .pending, .incident => {},
            }
        }
    };

    var probe = PublicationProbe{};
    var checkpoint_context: u8 = 0;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &checkpoint_context,
        .allocator = alloc,
        .persist = CheckpointProbe.persist,
    });
    usage.configurePublicationSink(.{
        .context = &probe,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const observation = try InvocationObservation.begin(&usage, .general);
    const completion: types.ModelCompletion = .{
        .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .usage = .{ .input_tokens = 130, .output_tokens = 25, .cache_read_tokens = 20, .cache_write_tokens = 10, .reasoning_tokens = 5 },
        .billing = .{
            .created_at_ms = 100,
            .model = "provider/model",
            .total_cost = 0.0123,
            .input_tokens = 130,
            .output_tokens = 25,
            .cache_read_tokens = 20,
            .cache_write_tokens = 10,
            .reasoning_tokens = 5,
            .billable_web_search_calls = 2,
        },
    };
    try observation.complete(
        alloc,
        completion.billing.?.model,
        completion,
        testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", true),
        null,
    );
    try observation.complete(
        alloc,
        completion.billing.?.model,
        completion,
        testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", true),
        null,
    );
    try observation.complete(alloc, completion.billing.?.model, completion, .{ .unavailable = .possibly_billed }, null);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), probe.generations);
    try std.testing.expectEqual(@as(f64, 0.0123), snapshot.total_cost);
    try std.testing.expectEqual(@as(u64, 130), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 25), snapshot.output_tokens);
    try std.testing.expectEqual(@as(u64, 20), snapshot.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 10), snapshot.cache_write_tokens);
    try std.testing.expectEqual(Availability.complete, snapshot.billing);
}

test "successful retry after ambiguous delivery retains known generation" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(
        alloc,
        "anthropic/claude-opus-4.8",
        .{
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
            .delivery_ambiguous = true,
        },
        testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", false),
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 1), snapshot.models.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), snapshot.total_cost, 1e-12);
}

test "wall duration resumes from the session creation time" {
    const alloc = std.testing.allocator;
    var first = Usage.initFresh();
    defer first.deinit(alloc);
    first.clock_ms = testTimestamp;
    try first.recordCommittedLines(4, 2);
    var saved = try first.snapshot(alloc);
    defer saved.deinit(alloc);
    const session_started_at_ms = testTimestamp() - 500;

    var resumed = Usage.initFresh();
    defer resumed.deinit(alloc);
    resumed.clock_ms = testTimestamp;
    try resumed.restore(alloc, saved, session_started_at_ms);
    var current = try resumed.snapshot(alloc);
    defer current.deinit(alloc);
    try std.testing.expect(current.wall_duration_complete);
    try std.testing.expectEqual(@as(u64, 500), current.wall_duration_ms);
    try std.testing.expect(current.code_complete);
    try std.testing.expectEqual(@as(u64, 4), current.lines_added);
    try std.testing.expectEqual(@as(u64, 2), current.lines_removed);
    try std.testing.expect(!resumed.isDirty());
}

test "usage restoration rejects unknown and future creation timestamps" {
    const alloc = std.testing.allocator;
    var source = Usage.initFresh();
    defer source.deinit(alloc);
    source.clock_ms = testTimestamp;
    var saved = try source.snapshot(alloc);
    defer saved.deinit(alloc);
    // A checkpoint's elapsed duration must not be added to durable wall time.
    saved.wall_duration_ms = 250;
    for ([_]i64{ -1, 0, testTimestamp(), testTimestamp() + 1 }) |started_at_ms| {
        var restored = Usage.initFresh();
        defer restored.deinit(alloc);
        restored.clock_ms = testTimestamp;
        try restored.restore(alloc, saved, started_at_ms);
        var snapshot = try restored.snapshot(alloc);
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(started_at_ms == testTimestamp(), snapshot.wall_duration_complete);
        try std.testing.expectEqual(@as(u64, 0), snapshot.wall_duration_ms);
    }
}

test "usage keeps more than sixteen exact resolved models" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const suffixes = "ABCDEFGHJKMNPQRST";
    for (suffixes, 0..) |suffix, index| {
        var id_buf: [30]u8 = undefined;
        const id = try std.fmt.bufPrint(
            &id_buf,
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FA{c}",
            .{suffix},
        );
        var model_buf: [64]u8 = undefined;
        const model = try std.fmt.bufPrint(&model_buf, "provider/model-{d}", .{index});
        const sequence = try usage.reserveInvocation(.general);
        try usage.finishObservedInvocation(
            alloc,
            sequence,
            1,
            .observed_generation,
            id,
            "https://ai-gateway.vercel.sh",
            null,
        );
        try usage.applyGeneration(alloc, .general, .{
            .id = id,
            .model = model,
            .total_cost = 0.001,
            .input_tokens = 1,
            .output_tokens = 1,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .billable_web_search_calls = 0,
        });
    }

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 17), snapshot.models.len);
    try std.testing.expectEqualStrings("provider/model-16", snapshot.models[16].model);
}

test "sixteenth pending generation is the capacity boundary" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    // Every suffix is a valid Crockford identifier character, so each id is a
    // distinct, well-formed generation id.
    const suffixes = "ABCDEFGHJKMNPQRST";
    try std.testing.expect(suffixes.len > max_pending_generations);

    for (suffixes[0..max_pending_generations]) |suffix| {
        var id_buf: [30]u8 = undefined;
        const id = try std.fmt.bufPrint(
            &id_buf,
            "gen_01ARZ3NDEKTSV4RRFFQ69G5FA{c}",
            .{suffix},
        );
        const sequence = try usage.reserveInvocation(.general);
        try usage.finishObservedInvocation(
            alloc,
            sequence,
            1,
            .observed_generation,
            id,
            "https://ai-gateway.vercel.sh",
            null,
        );
    }

    var at_capacity = try usage.snapshot(alloc);
    defer at_capacity.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, at_capacity.billing);
    try std.testing.expectEqual(
        @as(usize, max_pending_generations),
        at_capacity.pending.len,
    );

    var overflow_id_buf: [30]u8 = undefined;
    const overflow_id = try std.fmt.bufPrint(
        &overflow_id_buf,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FA{c}",
        .{suffixes[max_pending_generations]},
    );
    const overflow_sequence = try usage.reserveInvocation(.general);
    try std.testing.expectError(
        error.UsageCapacityExceeded,
        usage.finishObservedInvocation(
            alloc,
            overflow_sequence,
            1,
            .observed_generation,
            overflow_id,
            "https://ai-gateway.vercel.sh",
            null,
        ),
    );

    var overflowed = try usage.snapshot(alloc);
    defer overflowed.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, overflowed.billing);
    try std.testing.expectEqual(
        @as(usize, max_pending_generations),
        overflowed.pending.len,
    );
}

test "populated usage snapshot keeps the rollback-readable durable shape" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);

    const first_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        first_sequence,
        120,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        "team_alpha",
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "anthropic/claude-opus-4.8",
        .total_cost = 0.0125,
        .input_tokens = 100,
        .output_tokens = 40,
        .cache_read_tokens = 12,
        .cache_write_tokens = 8,
        .billable_web_search_calls = 1,
    });

    const second_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        second_sequence,
        90,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        .model = "openai/gpt-5.5",
        .total_cost = 0.004,
        .input_tokens = 200,
        .output_tokens = 25,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });

    // Leave the third invocation unresolved so the snapshot carries pending
    // identity that validation cannot reconstruct.
    const pending_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        pending_sequence,
        30,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
        "https://ai-gateway.vercel.sh",
        "team_beta",
    );
    try usage.recordCommittedLines(5, 3);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 2), snapshot.models.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.pending.len);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 18), parsed.value.object.count());
    try std.testing.expect(parsed.value.object.get("schema_version") == null);
    const persisted_models = parsed.value.object.get("models").?.array.items;
    for (persisted_models) |model| {
        try std.testing.expectEqual(@as(usize, 8), model.object.count());
    }
    const persisted_pending = parsed.value.object.get("pending").?.array.items;
    for (persisted_pending) |pending| {
        try std.testing.expectEqual(@as(usize, 8), pending.object.count());
    }
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);

    try std.testing.expectEqual(snapshot.billing, decoded.billing);
    try std.testing.expectEqual(snapshot.api_duration_complete, decoded.api_duration_complete);
    try std.testing.expectEqual(snapshot.wall_duration_complete, decoded.wall_duration_complete);
    try std.testing.expectEqual(snapshot.code_complete, decoded.code_complete);
    try std.testing.expectEqual(snapshot.next_sequence, decoded.next_sequence);
    try std.testing.expectEqual(snapshot.settled_through_sequence, decoded.settled_through_sequence);
    try std.testing.expectEqual(snapshot.api_duration_ms, decoded.api_duration_ms);
    try std.testing.expectEqual(snapshot.wall_duration_ms, decoded.wall_duration_ms);
    try std.testing.expectEqual(snapshot.lines_added, decoded.lines_added);
    try std.testing.expectEqual(snapshot.lines_removed, decoded.lines_removed);
    try std.testing.expect(snapshot.request_count != null);
    try std.testing.expect(decoded.request_count == null);
    try std.testing.expectEqual(@as(usize, 0), decoded.publication_backlog.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.incidents.len);

    try std.testing.expectEqual(snapshot.models.len, decoded.models.len);
    for (snapshot.models, decoded.models) |expected, actual| {
        try std.testing.expectEqualStrings(expected.model, actual.model);
        try std.testing.expectEqual(expected.first_sequence, actual.first_sequence);
        try std.testing.expectApproxEqAbs(expected.total_cost, actual.total_cost, 1e-12);
        try std.testing.expectEqual(expected.input_tokens, actual.input_tokens);
        try std.testing.expectEqual(expected.output_tokens, actual.output_tokens);
        try std.testing.expectEqual(expected.cache_read_tokens, actual.cache_read_tokens);
        try std.testing.expectEqual(expected.cache_write_tokens, actual.cache_write_tokens);
        try std.testing.expectEqual(
            expected.billable_web_search_calls,
            actual.billable_web_search_calls,
        );
    }

    try std.testing.expectEqual(snapshot.pending.len, decoded.pending.len);
    for (snapshot.pending, decoded.pending) |expected, actual| {
        try std.testing.expectEqualStrings(expected.id, actual.id);
        try std.testing.expectEqual(expected.sequence, actual.sequence);
        try std.testing.expectEqualStrings(expected.origin, actual.origin);
        try std.testing.expect(mem_utils.optionalEql(expected.team, actual.team));
    }

    const Publisher = struct {
        fn publish(_: *anyopaque, _: usage_report.ProfileEvent) !void {}
    };
    var publisher_context: u8 = 0;
    var resumed = Usage.initFresh();
    defer resumed.deinit(alloc);
    resumed.configurePublicationSink(.{
        .context = &publisher_context,
        .allocator = alloc,
        .publish = Publisher.publish,
    });
    try resumed.restore(alloc, decoded, 1);
    try resumed.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
        .model = "provider/new",
        .total_cost = 0.001,
        .input_tokens = 2,
        .output_tokens = 1,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });
    var continued = try resumed.snapshot(alloc);
    defer continued.deinit(alloc);
    try validateSnapshot(continued);
    try std.testing.expect(continued.reasoning_tokens == null);
    try std.testing.expect(continued.request_count == null);
    try std.testing.expectEqual(Availability.complete, continued.billing);
}

test "rich usage snapshot preserves optional metrics and recovery state" {
    const alloc = std.testing.allocator;
    const Publisher = struct {
        fn fail(_: *anyopaque, _: usage_report.ProfileEvent) !void {
            return error.InjectedPublicationFailure;
        }
    };
    var publisher_context: u8 = 0;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configurePublicationSink(.{
        .context = &publisher_context,
        .allocator = alloc,
        .publish = Publisher.fail,
    });

    const resolved_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        resolved_sequence,
        5,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 100,
        .model = "provider/model",
        .total_cost = 0.01,
        .input_tokens = 10,
        .output_tokens = 4,
        .cache_read_tokens = 2,
        .cache_write_tokens = 1,
        .reasoning_tokens = 3,
        .billable_web_search_calls = 0,
    });
    const pending_sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        pending_sequence,
        6,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        "https://ai-gateway.vercel.sh",
        "team_alpha",
    );

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try appendIncidentOwned(alloc, &snapshot, .{
        .occurred_at_ms = 90,
        .completeness = .incomplete,
    });
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);

    try std.testing.expectEqual(snapshot.reasoning_tokens, decoded.reasoning_tokens);
    try std.testing.expectEqual(snapshot.request_count, decoded.request_count);
    try std.testing.expectEqual(
        snapshot.models[0].reasoning_tokens,
        decoded.models[0].reasoning_tokens,
    );
    try std.testing.expectEqual(
        snapshot.models[0].request_count,
        decoded.models[0].request_count,
    );
    try std.testing.expectEqual(
        snapshot.pending[0].observed_at_ms,
        decoded.pending[0].observed_at_ms,
    );
    try std.testing.expectEqual(@as(usize, 1), decoded.publication_backlog.len);
    try std.testing.expect(usage_report.GenerationFact.eql(
        snapshot.publication_backlog[0],
        decoded.publication_backlog[0],
    ));
    try std.testing.expectEqualSlices(
        usage_report.Incident,
        snapshot.incidents,
        decoded.incidents,
    );
}

test "owned incident overflow retains every feature origin" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    const origins = std.enums.values(FeatureOrigin);
    for (0..max_usage_incidents + 1) |index| {
        try appendIncidentOwned(alloc, &snapshot, .{
            .occurred_at_ms = @intCast(index + 1),
            .completeness = .pending,
            .feature_origin = origins[index % origins.len],
        });
    }
    try std.testing.expectEqual(origins.len, snapshot.incidents.len);
    for (snapshot.incidents, origins) |incident, origin| {
        try std.testing.expectEqual(origin, incident.feature_origin);
        try std.testing.expectEqual(usage_report.Completeness.incomplete, incident.completeness);
        try std.testing.expectEqual(@as(i64, max_usage_incidents + 1), incident.occurred_at_ms);
    }
}

test "checkpoint snapshot does not join a completed reconciliation worker" {
    const Capture = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    const Worker = struct {
        gate: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            while (!self.gate.load(.seq_cst)) std.atomic.spinLoopHint();
        }
    };

    const alloc = std.testing.allocator;
    var capture = Capture{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &capture,
        .allocator = alloc,
        .persist = Capture.persist,
    });

    var gate = std.atomic.Value(bool).init(false);
    var worker = Worker{ .gate = &gate };
    usage.reconciliation_thread = try io_mod.spawnThread(
        .{},
        Worker.run,
        .{&worker},
    );
    usage.reconciliation_done.store(true, .seq_cst);
    defer gate.store(true, .seq_cst);

    try std.testing.expect(usage.persistCheckpoint());
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expect(usage.reconciliation_thread != null);

    gate.store(true, .seq_cst);
    usage.finishReconciliationIfDone();
    try std.testing.expect(usage.reconciliation_thread == null);
}

test "gateway observation checkpoints active and terminal usage states" {
    const Capture = struct {
        calls: usize = 0,
        billing: [2]Availability = undefined,
        api_duration_complete: [2]bool = undefined,
        pending_count: [2]usize = undefined,

        fn persist(raw: *anyopaque, snapshot: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const index = self.calls;
            self.billing[index] = snapshot.billing;
            self.api_duration_complete[index] = snapshot.api_duration_complete;
            self.pending_count[index] = snapshot.pending.len;
            self.calls += 1;
        }
    };

    const alloc = std.testing.allocator;
    var capture = Capture{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &capture,
        .allocator = alloc,
        .persist = Capture.persist,
    });

    const observation = try InvocationObservation.begin(&usage, .general);
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(Availability.incomplete, capture.billing[0]);
    try std.testing.expect(!capture.api_duration_complete[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.pending_count[0]);

    try observation.complete(
        alloc,
        "provider/model",
        .{ .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV" },
        testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", false),
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expectEqual(Availability.pending, capture.billing[1]);
    try std.testing.expect(capture.api_duration_complete[1]);
    try std.testing.expectEqual(@as(usize, 1), capture.pending_count[1]);
}

test "gateway observation does not proceed when active checkpoint fails" {
    const Reject = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.CheckpointRejected;
        }
    };

    const alloc = std.testing.allocator;
    var reject = Reject{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &reject,
        .allocator = alloc,
        .persist = Reject.persist,
    });

    try std.testing.expectError(
        error.CheckpointRejected,
        InvocationObservation.begin(&usage, .general),
    );
    try std.testing.expectEqual(@as(usize, 1), reject.calls);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.complete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
}

test "terminal checkpoint failure preserves request progress as incomplete" {
    const Reject = struct {
        calls: usize = 0,

        fn persist(raw: *anyopaque, _: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) return error.CheckpointRejected;
        }
    };

    const alloc = std.testing.allocator;
    var reject = Reject{};
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{
        .context = &reject,
        .allocator = alloc,
        .persist = Reject.persist,
    });

    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.fail(.unbilled);
    try std.testing.expectEqual(@as(usize, 2), reject.calls);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
}

test "pending generations naming an unknown provider are rejected" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(alloc, "provider/model", .{}, .{ .deferred = testGatewayUsageReference(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://provider.example",
    ) }, null);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.pending, snapshot.billing);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeSnapshot(&encoded.writer, snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var kept = try parseSnapshotValue(alloc, parsed.value);
    defer kept.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), kept.pending.len);

    const pending_entry = &parsed.value.object.getPtr("pending").?.array.items[0];
    pending_entry.object.getPtr("provider").?.* = .{ .string = "not a provider" };
    try std.testing.expectError(error.InvalidUsageSnapshot, parseSnapshotValue(alloc, parsed.value));
}

test "unreconcilable pending generations settle without retrying" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    var reference = testGatewayUsageReference(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://provider.example",
    );
    reference.provider.configured.binding = @splat(1);
    const observation = try InvocationObservation.begin(&usage, .general);
    try observation.complete(alloc, "provider/model", .{}, .{ .deferred = reference }, null);
    var cancel = std.atomic.Value(bool).init(false);
    reconcilePendingBlocking(
        &usage,
        alloc,
        &cancel,
        .{ .provider = reference.provider, .credential_identity = reference.credential_identity },
    );
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);
}

test "pending generation origins remain bounded transport inputs" {
    try validateOrigin("https://ai-gateway.vercel.sh");
    try validateOrigin("http://127.0.0.1:3000");
    try validateOrigin("https://provider.example");

    try std.testing.expectError(
        error.InvalidGatewayOrigin,
        validateOrigin(""),
    );
    try std.testing.expectError(
        error.InvalidGatewayOrigin,
        validateOrigin("https://provider.example\ninjected"),
    );
    var oversized: [max_origin_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(
        error.InvalidGatewayOrigin,
        validateOrigin(&oversized),
    );
}

test "terminal checkpoint writer failure stops invocation completion and releases its lock" {
    const Reject = struct {
        calls: usize = 0,
        fn persist(raw: *anyopaque, _: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) return error.SessionPersistenceUncertain;
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |deferred| {
        var reject = Reject{};
        var usage = Usage.initFresh();
        defer usage.deinit(alloc);
        usage.configureCheckpointSink(.{ .context = &reject, .allocator = alloc, .persist = Reject.persist });
        const observation = try InvocationObservation.begin(&usage, .general);
        try std.testing.expectError(error.SessionPersistenceUncertain, observation.complete(
            alloc,
            "provider/model",
            .{ .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV" },
            if (deferred) testGatewayUsageOutcome("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", false) else .{ .unavailable = .unbilled },
            null,
        ));
        try std.testing.expectEqual(@as(usize, 2), reject.calls);
        try std.testing.expect(usage.checkpoint_mutex.tryLock());
        usage.checkpoint_mutex.unlock(io_mod.getIo());
        var snapshot = try usage.snapshot(alloc);
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(Availability.incomplete, snapshot.billing);
    }
}

test "root usage checkpoints merge concurrent roots and inverted finish order once" {
    const alloc = std.testing.allocator;
    var aggregate = Usage.initFresh();
    defer aggregate.deinit(alloc);
    var first = Usage.initFresh();
    defer first.deinit(alloc);
    var second = Usage.initFresh();
    defer second.deinit(alloc);
    const first_call = try first.reserveInvocation(.general);
    const second_call = try second.reserveInvocation(.general);
    var first_pending = try first.snapshot(alloc);
    defer first_pending.deinit(alloc);
    var second_pending = try second.snapshot(alloc);
    defer second_pending.deinit(alloc);
    try aggregate.mergeRootCheckpoint(alloc, 11, first_pending);
    try aggregate.mergeRootCheckpoint(alloc, 12, second_pending);

    try second.finishObservedInvocation(alloc, second_call, 7, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", "https://ai-gateway.vercel.sh", null);
    try second.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        .model = "test-model",
        .total_cost = 0.3,
        .input_tokens = 20,
        .output_tokens = 6,
        .cache_read_tokens = 3,
        .cache_write_tokens = 1,
        .billable_web_search_calls = 1,
    });
    try second.recordCommittedLines(3, 1);
    var second_finished = try second.snapshot(alloc);
    defer second_finished.deinit(alloc);
    try aggregate.mergeRootCheckpoint(alloc, 12, second_finished);
    var during = try aggregate.snapshot(alloc);
    defer during.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), during.next_sequence);
    try std.testing.expectEqual(@as(u64, 0), during.settled_through_sequence);
    try std.testing.expectEqual(Availability.incomplete, during.billing);

    try first.finishObservedInvocation(alloc, first_call, 5, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", "https://ai-gateway.vercel.sh", null);
    try first.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .model = "test-model",
        .total_cost = 0.2,
        .input_tokens = 10,
        .output_tokens = 4,
        .cache_read_tokens = 2,
        .cache_write_tokens = 0,
        .billable_web_search_calls = 0,
    });
    try first.recordCommittedLines(2, 4);
    var first_finished = try first.snapshot(alloc);
    defer first_finished.deinit(alloc);
    const Writer = struct {
        aggregate: *Usage,
        turn_id: u64,
        checkpoint: Snapshot,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            for (0..8) |_| {
                self.aggregate.mergeRootCheckpoint(std.testing.allocator, self.turn_id, self.checkpoint) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    var one: Writer = .{ .aggregate = &aggregate, .turn_id = 11, .checkpoint = first_finished };
    var two: Writer = .{ .aggregate = &aggregate, .turn_id = 12, .checkpoint = second_finished };
    const thread_one = try io_mod.spawnThread(.{}, Writer.run, .{&one});
    const thread_two = io_mod.spawnThread(.{}, Writer.run, .{&two}) catch |err| {
        thread_one.join();
        return err;
    };
    thread_one.join();
    thread_two.join();
    if (one.failure) |err| return err;
    if (two.failure) |err| return err;
    var total = try aggregate.snapshot(alloc);
    defer total.deinit(alloc);
    try validateSnapshot(total);
    try std.testing.expectEqual(Availability.complete, total.billing);
    try std.testing.expectEqual(@as(u64, 2), total.settled_through_sequence);
    try std.testing.expectEqual(@as(u64, 12), total.api_duration_ms);
    try std.testing.expectEqual(@as(u64, 5), total.lines_added);
    try std.testing.expectEqual(@as(u64, 5), total.lines_removed);
    try std.testing.expectEqual(@as(u64, 2), total.origins.get(.general).invocation_count);
    try std.testing.expectEqual(@as(u64, 0), total.origins.get(.general).unbilled_count);
    try std.testing.expectEqual(@as(u64, 30), total.input_tokens);
    try std.testing.expectEqual(@as(u64, 10), total.output_tokens);
    try std.testing.expectEqual(@as(u64, 5), total.cache_read_tokens);
    try std.testing.expectEqual(@as(usize, 1), total.models.len);
    try std.testing.expectEqual(@as(u64, 30), total.models[0].input_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), total.total_cost, 1e-12);
    const tokens = aggregate.tokenTotals();
    try std.testing.expectEqual(total.input_tokens, tokens.input_tokens);
    try std.testing.expectEqual(total.output_tokens, tokens.output_tokens);
}

test "root usage checkpoint preserves background failure and side agent accounting on resume" {
    const alloc = std.testing.allocator;
    var aggregate = Usage.initFresh();
    defer aggregate.deinit(alloc);
    aggregate.clock_ms = testTimestamp;
    const side_call = try aggregate.reserveInvocation(.planner);
    aggregate.finishInvocation(side_call, 2, .unbilled);
    var background = Usage.initFresh();
    defer background.deinit(alloc);
    const successful = try background.reserveInvocation(.general);
    try background.finishObservedInvocation(alloc, successful, 3, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX", "https://ai-gateway.vercel.sh", null);
    try background.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
        .model = "test-model",
        .total_cost = 0.25,
        .input_tokens = 21,
        .output_tokens = 8,
        .cache_read_tokens = 2,
        .cache_write_tokens = 1,
        .billable_web_search_calls = 1,
    });
    const failed = try background.reserveInvocation(.general);
    background.finishInvocation(failed, 5, .ambiguous_delivery);
    var root = try background.snapshot(alloc);
    defer root.deinit(alloc);
    try aggregate.mergeRootCheckpoint(alloc, 20, root);
    try aggregate.mergeRootCheckpoint(alloc, 20, root);
    var saved = try aggregate.snapshot(alloc);
    defer saved.deinit(alloc);
    try validateSnapshot(saved);
    try std.testing.expectEqual(Availability.incomplete, saved.billing);
    try std.testing.expectEqual(@as(u64, 21), saved.input_tokens);
    try std.testing.expectEqual(@as(u64, 8), saved.output_tokens);
    try std.testing.expectEqual(@as(u64, 10), saved.api_duration_ms);
    try std.testing.expectEqual(@as(u64, 1), saved.origins.get(.planner).invocation_count);
    try std.testing.expectEqual(@as(u64, 2), saved.origins.get(.general).invocation_count);

    // Restoring the canonical checkpoint flattens old root contributions. Resume
    // never replays historical background checkpoints or restarts their tools.
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeRichSnapshot(&encoded.writer, saved);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    var restored = try parseSnapshotValue(alloc, parsed.value);
    defer restored.deinit(alloc);
    try aggregate.restore(alloc, restored, testTimestamp());
    var resumed_root = Usage.initFresh();
    defer resumed_root.deinit(alloc);
    const resumed_call = try resumed_root.reserveInvocation(.general);
    resumed_root.finishInvocation(resumed_call, 4, .unbilled);
    var resumed_checkpoint = try resumed_root.snapshot(alloc);
    defer resumed_checkpoint.deinit(alloc);
    try aggregate.mergeRootCheckpoint(alloc, 21, resumed_checkpoint);
    try aggregate.mergeRootCheckpoint(alloc, 21, resumed_checkpoint);
    var resumed = try aggregate.snapshot(alloc);
    defer resumed.deinit(alloc);
    try validateSnapshot(resumed);
    try std.testing.expectEqual(@as(u64, 21), resumed.input_tokens);
    try std.testing.expectEqual(@as(u64, 8), resumed.output_tokens);
    try std.testing.expectEqual(@as(u64, 14), resumed.api_duration_ms);
    try std.testing.expectEqual(@as(u64, 5), resumed.next_sequence);
    try std.testing.expectEqual(@as(u64, 1), resumed.origins.get(.planner).invocation_count);
}

test "root usage checkpoint retry persists the aggregate without double counting" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        calls: usize = 0,
        last_lines: u64 = 0,

        fn persist(raw: *anyopaque, snapshot: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try validateSnapshot(snapshot);
            if (self.calls == 1) return error.SessionCommitFailed;
            self.last_lines = snapshot.lines_added;
        }
    };
    var sink: Sink = .{};
    var aggregate = Usage.initFresh();
    defer aggregate.deinit(alloc);
    aggregate.configureCheckpointSink(.{ .context = &sink, .allocator = alloc, .persist = Sink.persist });
    try aggregate.recordCommittedLines(3, 0);
    var root = Usage.initFresh();
    defer root.deinit(alloc);
    try root.recordCommittedLines(4, 1);
    var checkpoint = try root.snapshot(alloc);
    defer checkpoint.deinit(alloc);
    try std.testing.expectError(error.SessionCommitFailed, aggregate.mergeRootCheckpoint(alloc, 7, checkpoint));
    try aggregate.mergeRootCheckpoint(alloc, 7, checkpoint);
    try aggregate.persistCheckpointRequired();
    try std.testing.expectEqual(@as(usize, 3), sink.calls);
    try std.testing.expectEqual(@as(u64, 7), sink.last_lines);
    try std.testing.expect(!aggregate.isDirty());
    var persisted = try aggregate.snapshot(alloc);
    defer persisted.deinit(alloc);
    try aggregate.recordCommittedLines(1, 0);
    aggregate.markClean(persisted);
    try std.testing.expect(aggregate.isDirty());
    var latest = try aggregate.snapshot(alloc);
    defer latest.deinit(alloc);
    aggregate.markClean(latest);
    try std.testing.expect(!aggregate.isDirty());
}

test "root usage checkpoints preserve pending generation authority and local sequences" {
    const alloc = std.testing.allocator;
    var aggregate = Usage.initFresh();
    defer aggregate.deinit(alloc);
    var first = Usage.initFresh();
    defer first.deinit(alloc);
    var second = Usage.initFresh();
    defer second.deinit(alloc);
    const one = try first.reserveInvocation(.general);
    const two = try second.reserveInvocation(.planner);
    try first.finishObservedInvocation(alloc, one, 1, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", "https://first.example", "team-first");
    try second.finishObservedInvocation(alloc, two, 2, .observed_generation, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW", "https://second.example", "team-second");
    var first_checkpoint = try first.snapshot(alloc);
    defer first_checkpoint.deinit(alloc);
    var second_checkpoint = try second.snapshot(alloc);
    defer second_checkpoint.deinit(alloc);
    try aggregate.mergeRootCheckpoint(alloc, 31, first_checkpoint);
    try aggregate.mergeRootCheckpoint(alloc, 32, second_checkpoint);
    var merged = try aggregate.snapshot(alloc);
    defer merged.deinit(alloc);
    try validateSnapshot(merged);
    try std.testing.expectEqual(Availability.pending, merged.billing);
    try std.testing.expectEqual(@as(usize, 2), merged.pending.len);
    try std.testing.expectEqual(@as(u64, 1), first_checkpoint.pending[0].sequence);
    try std.testing.expectEqual(@as(u64, 1), second_checkpoint.pending[0].sequence);
    try std.testing.expectEqual(@as(u64, 1), merged.pending[0].sequence);
    try std.testing.expectEqual(@as(u64, 2), merged.pending[1].sequence);
    try std.testing.expectEqualStrings("https://first.example", merged.pending[0].origin);
    try std.testing.expectEqualStrings("https://second.example", merged.pending[1].origin);
    try std.testing.expectEqualStrings("team-first", merged.pending[0].team.?);
    try std.testing.expectEqualStrings("team-second", merged.pending[1].team.?);
    try std.testing.expectEqual(FeatureOrigin.general, merged.pending[0].feature_origin);
    try std.testing.expectEqual(FeatureOrigin.planner, merged.pending[1].feature_origin);
    try std.testing.expectEqual(@as(u64, 1), aggregate.originUsage(.planner).invocation_count);
}

test "root usage checkpoint continuation keeps one contribution for the same TurnId" {
    const alloc = std.testing.allocator;
    const RootSink = struct {
        aggregate: *Usage,

        fn persist(raw: *anyopaque, snapshot: Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.aggregate.mergeRootCheckpoint(std.testing.allocator, 41, snapshot);
        }
    };
    var aggregate = Usage.initFresh();
    defer aggregate.deinit(alloc);
    var sink: RootSink = .{ .aggregate = &aggregate };
    var paused = Usage.initFresh();
    defer paused.deinit(alloc);
    paused.configureCheckpointSink(.{ .context = &sink, .allocator = alloc, .persist = RootSink.persist });
    const first = try InvocationObservation.begin(&paused, .general);
    try first.fail(.unbilled);
    try paused.recordCommittedLines(7, 2);
    try paused.persistCheckpointRequired();
    var checkpoint = try paused.snapshot(alloc);
    defer checkpoint.deinit(alloc);

    // The execution owner drains the old ledger before freezing its sink. Its
    // retained callbacks must never publish an older snapshot after transfer.
    paused.configureCheckpointSink(null);
    var continued = Usage.initFresh();
    defer continued.deinit(alloc);
    continued.clock_ms = testTimestamp;
    try continued.restore(alloc, checkpoint, testTimestamp());
    continued.configureCheckpointSink(.{ .context = &sink, .allocator = alloc, .persist = RootSink.persist });
    try continued.persistCheckpointRequired();
    const second = try InvocationObservation.begin(&continued, .general);
    try second.fail(.unbilled);
    try continued.recordCommittedLines(3, 1);
    try continued.persistCheckpointRequired();
    try paused.persistCheckpointRequired();
    var total = try aggregate.snapshot(alloc);
    defer total.deinit(alloc);
    try validateSnapshot(total);
    try std.testing.expectEqual(@as(u64, 3), total.next_sequence);
    try std.testing.expectEqual(@as(u64, 2), total.settled_through_sequence);
    try std.testing.expectEqual(@as(u64, 2), total.origins.get(.general).invocation_count);
    try std.testing.expectEqual(@as(u64, 2), total.origins.get(.general).unbilled_count);
    try std.testing.expectEqual(@as(u64, 10), total.lines_added);
    try std.testing.expectEqual(@as(u64, 3), total.lines_removed);
}

test "forecast cache rates preserve paired normalized request coverage and resume" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.beginCacheTurn(7);
    const requests = [_]types.Usage{
        // Anthropic normalization: base 10 + read 100 + creation 20 = 130.
        .{ .input_tokens = 130, .output_tokens = 1, .cache_read_tokens = 100, .cache_write_tokens = 20 },
        // OpenAI inclusive prompt count: do not add cached tokens again.
        .{ .input_tokens = 130, .output_tokens = 1, .cache_read_tokens = 100 },
        .{ .input_tokens = 9000, .output_tokens = 1 },
        .{ .input_tokens = 140, .output_tokens = 1, .cache_read_tokens = 0, .cache_write_tokens = 100 },
    };
    for (requests) |request| {
        const observation = try InvocationObservation.begin(&usage, .general);
        try observation.complete(alloc, "model", .{ .usage = request }, .{ .unavailable = .possibly_billed }, null);
    }
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(7).turn_bp);
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(null).session_bp);
    try std.testing.expectEqual(@as(?u16, null), usage.cacheRateSnapshot(null).turn_bp);
    var saved = try usage.snapshot(alloc);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), saved.cache_coverage.requests);
    try std.testing.expectEqual(@as(u64, 400), saved.cache_coverage.input_tokens);
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    try writeRichSnapshot(&writer.writer, saved);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, writer.written(), .{});
    defer parsed.deinit();
    var decoded = try parseSnapshotValue(alloc, parsed.value);
    defer decoded.deinit(alloc);
    var resumed = Usage.initFresh();
    defer resumed.deinit(alloc);
    try resumed.restore(alloc, decoded, 1);
    try std.testing.expectEqual(@as(?u16, 5000), resumed.cacheRateSnapshot(null).session_bp);
    resumed.beginCacheTurn(8);
    try std.testing.expectEqual(@as(?u16, null), resumed.cacheRateSnapshot(8).turn_bp);
    var canonical = Usage.initFresh();
    defer canonical.deinit(alloc);
    try canonical.mergeRootCheckpoint(alloc, 7, saved);
    try canonical.mergeRootCheckpoint(alloc, 7, saved);
    try std.testing.expectEqual(@as(?u16, 5000), canonical.cacheRateSnapshot(7).turn_bp);
    try std.testing.expectEqual(@as(?u16, 5000), canonical.cacheRateSnapshot(7).session_bp);
    _ = parsed.value.object.swapRemove("cache_coverage");
    var historical = try parseSnapshotValue(alloc, parsed.value);
    defer historical.deinit(alloc);
    try std.testing.expectEqual(@as(?u16, null), historical.cache_coverage.rate());
}

test "forecast cache rate excludes cache-reporting side origins" {
    const alloc = std.testing.allocator;
    var usage = Usage.initFresh();
    defer usage.deinit(alloc);
    usage.beginCacheTurn(7);
    const primary = try InvocationObservation.begin(&usage, .general);
    try primary.complete(alloc, "main-model", .{ .usage = .{ .input_tokens = 100, .output_tokens = 1, .cache_read_tokens = 50 } }, .{ .unavailable = .possibly_billed }, null);
    const planner = try InvocationObservation.begin(&usage, .planner);
    try planner.complete(alloc, "side-model", .{ .usage = .{ .input_tokens = 1000, .output_tokens = 1, .cache_read_tokens = 1000 } }, .{ .unavailable = .possibly_billed }, null);
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(7).turn_bp);
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(7).session_bp);
    var saved = try usage.snapshot(alloc);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), saved.cache_coverage.requests);
    try std.testing.expectEqual(@as(u64, 100), saved.cache_coverage.input_tokens);
    try std.testing.expectEqual(@as(u64, 1100), saved.input_tokens);
    try std.testing.expectEqual(@as(u64, 1050), saved.cache_read_tokens);
}
