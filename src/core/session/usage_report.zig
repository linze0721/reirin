const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

const max_model_bytes: usize = 1024;
const max_models: usize = 128;

/// Product feature attribution, independent of provider transport origins.
pub const FeatureOrigin = enum {
    general,
    // Kept only for persisted usage from the retired background tracker.
    architecture,
    planner,
    review,
    retro,
    dream,
    comic,
    // Kept for historical usage records.
    kata,
    explainer,
};

pub const Scope = enum {
    session,
    hours_24,
    days_7,
    days_30,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .session => "Session",
            .hours_24 => "24 hours",
            .days_7 => "7 days",
            .days_30 => "30 days",
        };
    }

    pub fn cliValue(self: Scope) ?[]const u8 {
        return switch (self) {
            .session => null,
            .hours_24 => "24h",
            .days_7 => "7d",
            .days_30 => "30d",
        };
    }

    fn durationMs(self: Scope) ?i64 {
        return switch (self) {
            .session => null,
            .hours_24 => std.time.ms_per_hour * 24,
            .days_7 => std.time.ms_per_day * 7,
            .days_30 => std.time.ms_per_day * 30,
        };
    }

    pub fn previous(self: Scope) Scope {
        return switch (self) {
            .session => .session,
            .hours_24 => .session,
            .days_7 => .hours_24,
            .days_30 => .days_7,
        };
    }

    pub fn next(self: Scope) Scope {
        return switch (self) {
            .session => .hours_24,
            .hours_24 => .days_7,
            .days_7 => .days_30,
            .days_30 => .days_30,
        };
    }
};

pub fn formatUtcDate(buf: *[24]u8, timestamp_ms: i64) []const u8 {
    if (timestamp_ms < 0) return "Unknown";
    const seconds: u64 = @intCast(@divFloor(timestamp_ms, std.time.ms_per_s));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const month = switch (month_day.month.numeric()) {
        1 => "Jan",
        2 => "Feb",
        3 => "Mar",
        4 => "Apr",
        5 => "May",
        6 => "Jun",
        7 => "Jul",
        8 => "Aug",
        9 => "Sep",
        10 => "Oct",
        11 => "Nov",
        12 => "Dec",
        else => unreachable,
    };
    return std.fmt.bufPrint(
        buf,
        "{s} {d}, {d}",
        .{ month, month_day.day_index + 1, year_day.year },
    ) catch unreachable;
}

pub const Completeness = enum {
    complete,
    pending,
    incomplete,
};

pub const Coverage = enum {
    not_started,
    partial,
    full,
};

pub const Incident = struct {
    occurred_at_ms: i64,
    completeness: Completeness,
    feature_origin: FeatureOrigin = .general,
};

pub const PendingMarker = struct {
    id: []u8,
    observed_at_ms: i64,
    feature_origin: FeatureOrigin = .general,

    pub fn deinit(self: *PendingMarker, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        self.* = undefined;
    }

    pub fn dupe(self: PendingMarker, alloc: Allocator) Allocator.Error!PendingMarker {
        return .{
            .id = try mem_utils.dupe(alloc, self.id),
            .observed_at_ms = self.observed_at_ms,
            .feature_origin = self.feature_origin,
        };
    }

    pub fn eql(first: PendingMarker, second: PendingMarker) bool {
        return std.mem.eql(u8, first.id, second.id) and
            first.observed_at_ms == second.observed_at_ms and
            first.feature_origin == second.feature_origin;
    }
};

pub const GenerationFact = struct {
    id: []u8,
    created_at_ms: i64,
    model: []u8,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64,
    billable_web_search_calls: u64 = 0,
    /// Unknown pricing preserves measured tokens without inventing a zero cost.
    total_cost: ?f64,
    /// The cost was estimated from catalog prices, not billed by the provider.
    estimated: bool = false,
    feature_origin: FeatureOrigin = .general,

    pub fn deinit(self: *GenerationFact, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }

    pub fn dupe(self: GenerationFact, alloc: Allocator) Allocator.Error!GenerationFact {
        const id = try mem_utils.dupe(alloc, self.id);
        errdefer mem_utils.free(alloc, id);
        return .{
            .id = id,
            .created_at_ms = self.created_at_ms,
            .model = try mem_utils.dupe(alloc, self.model),
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_write_tokens = self.cache_write_tokens,
            .reasoning_tokens = self.reasoning_tokens,
            .billable_web_search_calls = self.billable_web_search_calls,
            .total_cost = self.total_cost,
            .estimated = self.estimated,
            .feature_origin = self.feature_origin,
        };
    }

    pub fn eql(first: GenerationFact, second: GenerationFact) bool {
        return std.mem.eql(u8, first.id, second.id) and
            first.created_at_ms == second.created_at_ms and
            std.mem.eql(u8, first.model, second.model) and
            first.input_tokens == second.input_tokens and
            first.output_tokens == second.output_tokens and
            first.cache_read_tokens == second.cache_read_tokens and
            first.cache_write_tokens == second.cache_write_tokens and
            first.reasoning_tokens == second.reasoning_tokens and
            first.billable_web_search_calls == second.billable_web_search_calls and
            first.total_cost == second.total_cost and
            first.estimated == second.estimated and
            first.feature_origin == second.feature_origin;
    }
};

pub const ProfileEvent = union(enum) {
    generation: GenerationFact,
    pending: PendingMarker,
    incident: Incident,
};

pub const Totals = struct {
    total_tokens: u64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64,
    request_count: ?u64,
    total_cost: f64,
    /// Some of `total_cost` is a catalog-price estimate rather than billing.
    cost_estimated: bool = false,
};

/// Usage attributed to one feature within its owning ledger.
/// Admitted calls without reconciled billing keep their spend unknown.
pub const OriginUsage = struct {
    invocation_count: u64 = 0,
    unbilled_count: u64 = 0,
    settled: MutableTotals = .{},
    incomplete: bool = false,

    pub fn hasUsage(self: OriginUsage) bool {
        return self.invocation_count > 0 or self.incomplete;
    }

    pub fn costComplete(self: OriginUsage) bool {
        return !self.incomplete and self.invocation_count == self.unbilled_count + self.settled.request_count;
    }

    pub fn totals(self: OriginUsage) error{UsageOverflow}!Totals {
        return self.settled.freeze(true);
    }

    pub fn addFact(self: *OriginUsage, fact: GenerationFact) error{UsageOverflow}!void {
        try self.settled.add(fact);
        if (fact.total_cost == null) self.incomplete = true;
    }

    pub fn merge(self: *OriginUsage, other: OriginUsage) error{UsageOverflow}!void {
        self.invocation_count = std.math.add(u64, self.invocation_count, other.invocation_count) catch return error.UsageOverflow;
        self.unbilled_count = std.math.add(u64, self.unbilled_count, other.unbilled_count) catch return error.UsageOverflow;
        inline for (.{ "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "request_count" }) |field| {
            @field(self.settled, field) = std.math.add(u64, @field(self.settled, field), @field(other.settled, field)) catch return error.UsageOverflow;
        }
        self.settled.reasoning_tokens = if (self.settled.reasoning_tokens) |current|
            if (other.settled.reasoning_tokens) |reasoning|
                std.math.add(u64, current, reasoning) catch return error.UsageOverflow
            else
                null
        else
            null;
        self.settled.total_cost += other.settled.total_cost;
        if (!std.math.isFinite(self.settled.total_cost)) return error.UsageOverflow;
        self.settled.cost_estimated = self.settled.cost_estimated or other.settled.cost_estimated;
        self.incomplete = self.incomplete or other.incomplete;
    }
};

pub const OriginUsages = std.EnumArray(FeatureOrigin, OriginUsage);

pub const ModelUsage = struct {
    model: []u8,
    totals: Totals,

    pub fn deinit(self: *ModelUsage, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }
};

pub const SessionActivity = struct {
    api_duration_complete: bool,
    wall_duration_complete: bool,
    code_complete: bool,
    api_duration_ms: u64,
    wall_duration_ms: u64,
    lines_added: u64,
    lines_removed: u64,
};

pub const SessionModelSource = struct {
    model: []const u8,
    total_cost: f64,
    cost_estimated: bool = false,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64,
    request_count: ?u64,
};

pub const SessionSource = struct {
    snapshot_time_ms: i64,
    session_started_at_ms: i64,
    completeness: Completeness,
    total_cost: f64,
    cost_estimated: bool = false,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64,
    request_count: ?u64,
    models: []const SessionModelSource,
    activity: SessionActivity,
    origins: OriginUsages = .initFill(.{}),
};

pub const Snapshot = struct {
    scope: Scope,
    snapshot_time_ms: i64,
    window_start_ms: i64,
    coverage_started_at_ms: ?i64,
    coverage: Coverage,
    completeness: Completeness,
    totals: ?Totals,
    models: []ModelUsage,
    /// Turn count for the attached session, independent of the report window.
    history_turns: ?u64 = null,
    session_activity: ?SessionActivity = null,
    origins: OriginUsages = .initFill(.{}),

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        for (self.models) |*model| model.deinit(alloc);
        mem_utils.free(alloc, self.models);
        self.* = undefined;
    }

    pub fn dupe(self: Snapshot, alloc: Allocator) Allocator.Error!Snapshot {
        const models = try alloc.alloc(ModelUsage, self.models.len);
        errdefer mem_utils.free(alloc, models);
        var copied: usize = 0;
        errdefer for (models[0..copied]) |*model| model.deinit(alloc);
        for (self.models, 0..) |model, index| {
            models[index] = .{
                .model = try mem_utils.dupe(alloc, model.model),
                .totals = model.totals,
            };
            copied += 1;
        }
        return .{
            .scope = self.scope,
            .snapshot_time_ms = self.snapshot_time_ms,
            .window_start_ms = self.window_start_ms,
            .coverage_started_at_ms = self.coverage_started_at_ms,
            .coverage = self.coverage,
            .completeness = self.completeness,
            .totals = self.totals,
            .models = models,
            .history_turns = self.history_turns,
            .session_activity = self.session_activity,
            .origins = self.origins,
        };
    }
};

pub const BuildError = Allocator.Error || error{
    InvalidGenerationFact,
    InvalidSnapshotTime,
    UsageCapacityExceeded,
    UsageOverflow,
};

const MutableTotals = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    reasoning_tokens: ?u64 = 0,
    request_count: u64 = 0,
    total_cost: f64 = 0,
    cost_estimated: bool = false,

    fn add(self: *MutableTotals, fact: GenerationFact) error{UsageOverflow}!void {
        self.input_tokens = std.math.add(u64, self.input_tokens, fact.input_tokens) catch
            return error.UsageOverflow;
        self.output_tokens = std.math.add(u64, self.output_tokens, fact.output_tokens) catch
            return error.UsageOverflow;
        self.cache_read_tokens = std.math.add(
            u64,
            self.cache_read_tokens,
            fact.cache_read_tokens,
        ) catch return error.UsageOverflow;
        self.cache_write_tokens = std.math.add(
            u64,
            self.cache_write_tokens,
            fact.cache_write_tokens,
        ) catch return error.UsageOverflow;
        self.request_count = std.math.add(u64, self.request_count, 1) catch
            return error.UsageOverflow;
        self.reasoning_tokens = if (self.reasoning_tokens) |current|
            if (fact.reasoning_tokens) |reasoning|
                std.math.add(u64, current, reasoning) catch return error.UsageOverflow
            else
                null
        else
            null;
        if (fact.total_cost) |cost| {
            const next_cost = self.total_cost + cost;
            if (!std.math.isFinite(next_cost)) return error.UsageOverflow;
            self.total_cost = next_cost;
            self.cost_estimated = self.cost_estimated or fact.estimated;
        }
    }

    fn freeze(self: MutableTotals, request_count_available: bool) error{UsageOverflow}!Totals {
        return .{
            .total_tokens = std.math.add(
                u64,
                self.input_tokens,
                self.output_tokens,
            ) catch return error.UsageOverflow,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_write_tokens = self.cache_write_tokens,
            .reasoning_tokens = if (self.request_count == 0)
                null
            else
                self.reasoning_tokens,
            .request_count = if (request_count_available) self.request_count else null,
            .total_cost = self.total_cost,
            .cost_estimated = self.cost_estimated,
        };
    }
};

const MutableModel = struct {
    model: []u8,
    totals: MutableTotals = .{},

    fn deinit(self: *MutableModel, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        self.* = undefined;
    }
};

/// Converts an authoritative session aggregate into the same owned projection
/// used by rolling usage. Session arithmetic is copied, never reconstructed
/// from the model rows.
pub fn buildSessionSnapshot(
    alloc: Allocator,
    source: SessionSource,
) BuildError!Snapshot {
    if (source.snapshot_time_ms < 0 or
        source.session_started_at_ms < 0 or
        source.session_started_at_ms > source.snapshot_time_ms or
        !std.math.isFinite(source.total_cost) or
        source.total_cost < 0 or
        source.cache_read_tokens > source.input_tokens or
        source.cache_write_tokens > source.input_tokens)
    {
        return error.InvalidSnapshotTime;
    }
    if (source.reasoning_tokens) |reasoning| {
        if (reasoning > source.output_tokens) return error.InvalidGenerationFact;
    }

    if (source.models.len > max_models) return error.UsageCapacityExceeded;

    const total_tokens = std.math.add(
        u64,
        source.input_tokens,
        source.output_tokens,
    ) catch return error.UsageOverflow;
    const models = try alloc.alloc(ModelUsage, source.models.len);
    errdefer mem_utils.free(alloc, models);
    var built_models: usize = 0;
    errdefer for (models[0..built_models]) |*model| model.deinit(alloc);
    for (source.models, 0..) |source_model, index| {
        if (source_model.model.len == 0 or
            source_model.model.len > max_model_bytes or
            !std.math.isFinite(source_model.total_cost) or
            source_model.total_cost < 0 or
            source_model.cache_read_tokens > source_model.input_tokens or
            source_model.cache_write_tokens > source_model.input_tokens)
        {
            return error.InvalidGenerationFact;
        }
        if (source_model.reasoning_tokens) |reasoning| {
            if (reasoning > source_model.output_tokens) {
                return error.InvalidGenerationFact;
            }
        }
        for (source_model.model) |byte| {
            if (byte < 0x21 or byte > 0x7e) {
                return error.InvalidGenerationFact;
            }
        }
        models[index] = .{
            .model = try mem_utils.dupe(alloc, source_model.model),
            .totals = .{
                .total_tokens = std.math.add(
                    u64,
                    source_model.input_tokens,
                    source_model.output_tokens,
                ) catch return error.UsageOverflow,
                .input_tokens = source_model.input_tokens,
                .output_tokens = source_model.output_tokens,
                .cache_read_tokens = source_model.cache_read_tokens,
                .cache_write_tokens = source_model.cache_write_tokens,
                .reasoning_tokens = source_model.reasoning_tokens,
                .request_count = source_model.request_count,
                .total_cost = source_model.total_cost,
                .cost_estimated = source_model.cost_estimated,
            },
        };
        built_models += 1;
    }
    sort_utils.sort(ModelUsage, models, {}, modelUsageLessThan);

    return .{
        .scope = .session,
        .snapshot_time_ms = source.snapshot_time_ms,
        .window_start_ms = source.session_started_at_ms,
        .coverage_started_at_ms = source.session_started_at_ms,
        .coverage = .full,
        .completeness = source.completeness,
        .totals = .{
            .total_tokens = total_tokens,
            .input_tokens = source.input_tokens,
            .output_tokens = source.output_tokens,
            .cache_read_tokens = source.cache_read_tokens,
            .cache_write_tokens = source.cache_write_tokens,
            .reasoning_tokens = source.reasoning_tokens,
            .request_count = source.request_count,
            .total_cost = source.total_cost,
            .cost_estimated = source.cost_estimated,
        },
        .models = models,
        .session_activity = source.activity,
        .origins = source.origins,
    };
}

pub fn validateFact(fact: GenerationFact) error{InvalidGenerationFact}!void {
    if (!types.validGatewayGenerationId(fact.id) or
        fact.created_at_ms < 0 or
        fact.model.len == 0 or
        fact.model.len > max_model_bytes or
        fact.cache_read_tokens > fact.input_tokens or
        fact.cache_write_tokens > fact.input_tokens)
    {
        return error.InvalidGenerationFact;
    }
    if (fact.total_cost) |cost| {
        if (!std.math.isFinite(cost) or cost < 0) return error.InvalidGenerationFact;
    } else if (fact.estimated) {
        return error.InvalidGenerationFact;
    }
    if (fact.reasoning_tokens) |reasoning| {
        if (reasoning > fact.output_tokens) return error.InvalidGenerationFact;
    }
    for (fact.model) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidGenerationFact;
    }
}

pub fn validatePendingMarker(
    marker: PendingMarker,
) error{InvalidPendingMarker}!void {
    if (!types.validGatewayGenerationId(marker.id) or marker.observed_at_ms < 0) {
        return error.InvalidPendingMarker;
    }
}

pub fn validateIncident(incident: Incident) error{InvalidUsageIncident}!void {
    if (incident.occurred_at_ms < 0 or
        (incident.completeness != .pending and
            incident.completeness != .incomplete))
    {
        return error.InvalidUsageIncident;
    }
}

/// Builds an owned rolling snapshot from validated facts and an explicit time.
/// The caller must call `Snapshot.deinit`.
pub fn buildRollingSnapshot(
    alloc: Allocator,
    scope: Scope,
    snapshot_time_ms: i64,
    coverage_started_at_ms: ?i64,
    facts: []const GenerationFact,
    incidents: []const Incident,
) BuildError!Snapshot {
    const duration_ms = scope.durationMs() orelse return error.InvalidSnapshotTime;
    if (snapshot_time_ms < 0) return error.InvalidSnapshotTime;
    const window_start_ms = std.math.sub(i64, snapshot_time_ms, duration_ms) catch
        return error.InvalidSnapshotTime;
    var visible_coverage_started_at_ms = coverage_started_at_ms;
    if (coverage_started_at_ms) |started_at_ms| {
        if (started_at_ms < 0) return error.InvalidSnapshotTime;
        if (started_at_ms > snapshot_time_ms) {
            visible_coverage_started_at_ms = null;
        }
    }

    var completeness: Completeness = .complete;
    var origins: OriginUsages = .initFill(.{});
    for (incidents) |incident| {
        if (incident.occurred_at_ms < window_start_ms or
            incident.occurred_at_ms >= snapshot_time_ms)
        {
            continue;
        }
        completeness = switch (incident.completeness) {
            .incomplete => .incomplete,
            .pending => if (completeness == .complete) .pending else completeness,
            .complete => completeness,
        };
        origins.getPtr(incident.feature_origin).incomplete = true;
    }

    const coverage: Coverage = if (visible_coverage_started_at_ms) |started_at_ms|
        if (started_at_ms <= window_start_ms) .full else .partial
    else
        .not_started;
    if (coverage == .not_started) {
        return emptySnapshot(
            alloc,
            scope,
            snapshot_time_ms,
            window_start_ms,
            null,
            .not_started,
            completeness,
        );
    }

    var seen: std.StringHashMapUnmanaged(GenerationFact) = .empty;
    defer seen.deinit(alloc);
    var model_indexes: std.StringHashMapUnmanaged(usize) = .empty;
    defer model_indexes.deinit(alloc);
    var mutable_models: std.ArrayList(MutableModel) = .empty;
    defer {
        for (mutable_models.items) |*model| model.deinit(alloc);
        mutable_models.deinit(alloc);
    }
    var totals: MutableTotals = .{};

    for (facts) |fact| {
        try validateFact(fact);
        if (fact.created_at_ms < window_start_ms or fact.created_at_ms >= snapshot_time_ms) {
            continue;
        }
        const seen_result = try seen.getOrPut(alloc, fact.id);
        if (seen_result.found_existing) {
            if (!GenerationFact.eql(seen_result.value_ptr.*, fact)) {
                completeness = .incomplete;
                origins.getPtr(fact.feature_origin).incomplete = true;
                origins.getPtr(seen_result.value_ptr.feature_origin).incomplete = true;
            }
            continue;
        }
        seen_result.value_ptr.* = fact;
        if (fact.total_cost == null) completeness = .incomplete;

        try totals.add(fact);
        const origin = origins.getPtr(fact.feature_origin);
        origin.invocation_count += 1;
        try origin.addFact(fact);
        const model_result = try model_indexes.getOrPut(alloc, fact.model);
        if (!model_result.found_existing) {
            if (mutable_models.items.len == max_models) {
                return error.UsageCapacityExceeded;
            }
            const owned_model = try mem_utils.dupe(alloc, fact.model);
            errdefer mem_utils.free(alloc, owned_model);
            try mutable_models.append(alloc, .{ .model = owned_model });
            model_result.value_ptr.* = mutable_models.items.len - 1;
        }
        try mutable_models.items[model_result.value_ptr.*].totals.add(fact);
    }

    const models = try alloc.alloc(ModelUsage, mutable_models.items.len);
    errdefer mem_utils.free(alloc, models);
    var built_models: usize = 0;
    errdefer for (models[0..built_models]) |*model| model.deinit(alloc);
    for (mutable_models.items, 0..) |*model, index| {
        models[index] = .{
            .model = model.model,
            .totals = try model.totals.freeze(true),
        };
        model.model = &.{};
        built_models += 1;
    }
    sort_utils.sort(ModelUsage, models, {}, modelUsageLessThan);

    return .{
        .scope = scope,
        .snapshot_time_ms = snapshot_time_ms,
        .window_start_ms = window_start_ms,
        .coverage_started_at_ms = visible_coverage_started_at_ms,
        .coverage = coverage,
        .completeness = completeness,
        .totals = try totals.freeze(true),
        .models = models,
        .origins = origins,
    };
}

fn emptySnapshot(
    alloc: Allocator,
    scope: Scope,
    snapshot_time_ms: i64,
    window_start_ms: i64,
    coverage_started_at_ms: ?i64,
    coverage: Coverage,
    completeness: Completeness,
) Allocator.Error!Snapshot {
    return .{
        .scope = scope,
        .snapshot_time_ms = snapshot_time_ms,
        .window_start_ms = window_start_ms,
        .coverage_started_at_ms = coverage_started_at_ms,
        .coverage = coverage,
        .completeness = completeness,
        .totals = null,
        .models = try alloc.alloc(ModelUsage, 0),
    };
}

fn modelUsageLessThan(_: void, first: ModelUsage, second: ModelUsage) bool {
    if (first.totals.total_tokens != second.totals.total_tokens) {
        return first.totals.total_tokens > second.totals.total_tokens;
    }
    if (first.totals.total_cost != second.totals.total_cost) {
        return first.totals.total_cost > second.totals.total_cost;
    }
    return std.mem.order(u8, first.model, second.model) == .lt;
}

fn testFact(
    id: []u8,
    model: []u8,
    created_at_ms: i64,
    input_tokens: u64,
    output_tokens: u64,
    total_cost: f64,
) GenerationFact {
    return .{
        .id = id,
        .created_at_ms = created_at_ms,
        .model = model,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = 0,
        .total_cost = total_cost,
    };
}

test "rolling snapshots use closed-open boundaries and stable usage-first ordering" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    var facts = [_]GenerationFact{
        testFact(
            @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            @constCast("z/model"),
            now - std.time.ms_per_day * 30,
            3,
            2,
            1,
        ),
        testFact(
            @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"),
            @constCast("b/model"),
            now - 1,
            5,
            5,
            2,
        ),
        testFact(
            @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAX"),
            @constCast("a/model"),
            now - 2,
            5,
            5,
            2,
        ),
        testFact(
            @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAY"),
            @constCast("excluded/model"),
            now,
            100,
            100,
            100,
        ),
    };
    var snapshot = try buildRollingSnapshot(
        alloc,
        .days_30,
        now,
        0,
        &facts,
        &.{},
    );
    defer snapshot.deinit(alloc);

    try std.testing.expectEqual(Coverage.full, snapshot.coverage);
    try std.testing.expectEqual(@as(u64, 25), snapshot.totals.?.total_tokens);
    try std.testing.expectEqual(@as(usize, 3), snapshot.models.len);
    try std.testing.expectEqualStrings("a/model", snapshot.models[0].model);
    try std.testing.expectEqualStrings("b/model", snapshot.models[1].model);
    try std.testing.expectEqualStrings("z/model", snapshot.models[2].model);
}

test "rolling snapshots dedupe exact facts and fail closed on conflicts and incidents" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    const original = testFact(
        @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        @constCast("provider/model"),
        now - 1,
        4,
        2,
        0.5,
    );
    const duplicate = original;
    var conflict = original;
    conflict.output_tokens = 3;

    var exact = try buildRollingSnapshot(
        alloc,
        .hours_24,
        now,
        0,
        &.{ original, duplicate },
        &.{},
    );
    defer exact.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 6), exact.totals.?.total_tokens);
    try std.testing.expectEqual(@as(u64, 1), exact.totals.?.request_count.?);

    var conflicted = try buildRollingSnapshot(
        alloc,
        .hours_24,
        now,
        0,
        &.{ original, conflict },
        &.{},
    );
    defer conflicted.deinit(alloc);
    try std.testing.expectEqual(Completeness.incomplete, conflicted.completeness);
    try std.testing.expectEqual(@as(u64, 6), conflicted.totals.?.total_tokens);

    var pending = try buildRollingSnapshot(
        alloc,
        .hours_24,
        now,
        0,
        &.{original},
        &.{.{ .occurred_at_ms = now - 1, .completeness = .pending }},
    );
    defer pending.deinit(alloc);
    try std.testing.expectEqual(Completeness.pending, pending.completeness);
    try std.testing.expectEqual(@as(u64, 6), pending.totals.?.total_tokens);
}

test "rolling snapshots distinguish tracking start from measured zero" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    var unstarted = try buildRollingSnapshot(
        alloc,
        .days_7,
        now,
        null,
        &.{},
        &.{},
    );
    defer unstarted.deinit(alloc);
    try std.testing.expectEqual(Coverage.not_started, unstarted.coverage);
    try std.testing.expectEqual(Completeness.complete, unstarted.completeness);
    try std.testing.expect(unstarted.totals == null);

    var concurrently_started = try buildRollingSnapshot(
        alloc,
        .days_7,
        now,
        now + 1,
        &.{},
        &.{},
    );
    defer concurrently_started.deinit(alloc);
    try std.testing.expectEqual(
        Coverage.not_started,
        concurrently_started.coverage,
    );
    try std.testing.expect(concurrently_started.coverage_started_at_ms == null);
    try std.testing.expect(concurrently_started.totals == null);

    var unknown = try buildRollingSnapshot(
        alloc,
        .days_7,
        now,
        null,
        &.{},
        &.{.{ .occurred_at_ms = now - 1, .completeness = .incomplete }},
    );
    defer unknown.deinit(alloc);
    try std.testing.expectEqual(Coverage.not_started, unknown.coverage);
    try std.testing.expectEqual(Completeness.incomplete, unknown.completeness);
    try std.testing.expect(unknown.totals == null);

    var measured = try buildRollingSnapshot(
        alloc,
        .days_7,
        now,
        now - std.time.ms_per_day,
        &.{},
        &.{},
    );
    defer measured.deinit(alloc);
    try std.testing.expectEqual(Coverage.partial, measured.coverage);
    try std.testing.expectEqual(@as(u64, 0), measured.totals.?.total_tokens);
}

test "non-complete session snapshots preserve known totals and activity" {
    const alloc = std.testing.allocator;
    const activity = SessionActivity{
        .api_duration_complete = true,
        .wall_duration_complete = false,
        .code_complete = true,
        .api_duration_ms = 1200,
        .wall_duration_ms = 3400,
        .lines_added = 5,
        .lines_removed = 2,
    };
    for ([_]Completeness{ .pending, .incomplete }) |completeness| {
        var snapshot = try buildSessionSnapshot(alloc, .{
            .snapshot_time_ms = 200,
            .session_started_at_ms = 100,
            .completeness = completeness,
            .total_cost = 0,
            .input_tokens = 0,
            .output_tokens = 0,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = null,
            .request_count = null,
            .models = &.{},
            .activity = activity,
        });
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(u64, 0), snapshot.totals.?.total_tokens);
        try std.testing.expectEqual(activity, snapshot.session_activity.?);
    }
}

test "rolling snapshots retain unpriced cache tokens and known cost lower bounds" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    var billed = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), now - 3, 10, 4, 0.25);
    billed.cache_read_tokens = 3;
    var estimated = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"), @constCast("provider/model"), now - 2, 8, 2, 0.5);
    estimated.cache_write_tokens = 2;
    estimated.estimated = true;
    var unpriced = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAX"), @constCast("provider/model"), now - 1, 12, 3, 0);
    unpriced.total_cost = null;
    unpriced.cache_read_tokens = 7;
    unpriced.cache_write_tokens = 4;
    unpriced.feature_origin = .architecture;

    var snapshot = try buildRollingSnapshot(alloc, .days_30, now, 0, &.{ billed, estimated, unpriced, unpriced }, &.{});
    defer snapshot.deinit(alloc);
    const totals = snapshot.totals.?;
    try std.testing.expectEqual(Completeness.incomplete, snapshot.completeness);
    try std.testing.expectEqual(@as(u64, 39), totals.total_tokens);
    try std.testing.expectEqual(@as(u64, 30), totals.input_tokens);
    try std.testing.expectEqual(@as(u64, 9), totals.output_tokens);
    try std.testing.expectEqual(@as(u64, 10), totals.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 6), totals.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 3), totals.request_count.?);
    try std.testing.expectEqual(@as(f64, 0.75), totals.total_cost);
    try std.testing.expect(totals.cost_estimated);
    try std.testing.expectEqual(@as(usize, 1), snapshot.models.len);
    try std.testing.expectEqualDeep(totals, snapshot.models[0].totals);
    try std.testing.expect(!snapshot.origins.get(.architecture).costComplete());
    const architecture_totals = try snapshot.origins.get(.architecture).totals();
    try std.testing.expectEqual(@as(u64, 15), architecture_totals.total_tokens);
    try std.testing.expectEqual(@as(u64, 7), architecture_totals.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 4), architecture_totals.cache_write_tokens);
    try std.testing.expect(!architecture_totals.cost_estimated);
}

test "unpriced facts are incomplete rather than estimated zero and age out of windows" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    var unpriced = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), now - std.time.ms_per_day * 2, 12, 3, 0);
    unpriced.total_cost = null;
    unpriced.cache_read_tokens = 7;
    unpriced.cache_write_tokens = 4;
    var free = unpriced;
    free.total_cost = 0;
    try std.testing.expect(!GenerationFact.eql(unpriced, free));

    var snapshot = try buildRollingSnapshot(alloc, .days_30, now, 0, &.{unpriced}, &.{});
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(Completeness.incomplete, snapshot.completeness);
    try std.testing.expectEqual(@as(u64, 15), snapshot.totals.?.total_tokens);
    try std.testing.expectEqual(@as(u64, 7), snapshot.totals.?.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 4), snapshot.totals.?.cache_write_tokens);
    try std.testing.expectEqual(@as(f64, 0), snapshot.totals.?.total_cost);
    try std.testing.expect(!snapshot.totals.?.cost_estimated);

    var recent = try buildRollingSnapshot(alloc, .hours_24, now, 0, &.{unpriced}, &.{});
    defer recent.deinit(alloc);
    try std.testing.expectEqual(Completeness.complete, recent.completeness);
    try std.testing.expectEqual(@as(u64, 0), recent.totals.?.total_tokens);
}

test "generation fact validation distinguishes unknown estimated and invalid costs" {
    var fact = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), 1, 12, 3, 0);
    fact.total_cost = null;
    try validateFact(fact);
    fact.estimated = true;
    try std.testing.expectError(error.InvalidGenerationFact, validateFact(fact));
    fact.total_cost = 0;
    try validateFact(fact);
    fact.total_cost = -1;
    try std.testing.expectError(error.InvalidGenerationFact, validateFact(fact));
    fact.total_cost = std.math.inf(f64);
    try std.testing.expectError(error.InvalidGenerationFact, validateFact(fact));
    fact.total_cost = std.math.nan(f64);
    try std.testing.expectError(error.InvalidGenerationFact, validateFact(fact));
}

test "rolling snapshots aggregate planner origins without changing totals or deduplication" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    const general = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), now - 3, 10, 4, 0.25);
    var architecture = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"), @constCast("provider/model"), now - 2, 8, 2, 0.5);
    architecture.feature_origin = .architecture;
    var planner = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAX"), @constCast("provider/model"), now - 1, 12, 3, 0.125);
    planner.feature_origin = .planner;
    planner.cache_read_tokens = 7;
    planner.estimated = true;

    var snapshot = try buildRollingSnapshot(alloc, .days_30, now, 0, &.{ general, architecture, planner, planner }, &.{});
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 39), snapshot.totals.?.total_tokens);
    try std.testing.expectEqual(@as(?u64, 3), snapshot.totals.?.request_count);
    try std.testing.expectEqual(@as(f64, 0.875), snapshot.totals.?.total_cost);
    const planner_usage = snapshot.origins.get(.planner);
    try std.testing.expectEqual(@as(u64, 1), planner_usage.invocation_count);
    try std.testing.expectEqual(@as(u64, 15), (try planner_usage.totals()).total_tokens);
    try std.testing.expectEqual(@as(u64, 7), planner_usage.settled.cache_read_tokens);
    try std.testing.expect(planner_usage.costComplete());
    try std.testing.expect(planner_usage.settled.cost_estimated);
    try std.testing.expectEqual(@as(u64, 14), (try snapshot.origins.get(.general).totals()).total_tokens);
    try std.testing.expectEqual(@as(u64, 10), (try snapshot.origins.get(.architecture).totals()).total_tokens);

    var conflicted = planner;
    conflicted.feature_origin = .architecture;
    var conflict = try buildRollingSnapshot(alloc, .days_30, now, 0, &.{ planner, conflicted }, &.{});
    defer conflict.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 15), conflict.totals.?.total_tokens);
    try std.testing.expect(!conflict.origins.get(.planner).costComplete());
    try std.testing.expect(!conflict.origins.get(.architecture).costComplete());
    try std.testing.expect(conflict.origins.get(.general).costComplete());
}

test "rolling usage serves every dashboard scope from the same measured facts" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    const facts = [_]GenerationFact{
        testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), now - 1, 10, 4, 0.25),
        testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAW"), @constCast("provider/model"), now - std.time.ms_per_day * 2, 20, 8, 0.5),
        testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAX"), @constCast("provider/model"), now - std.time.ms_per_day * 10, 30, 12, 0.75),
    };
    for ([_]struct { scope: Scope, tokens: u64 }{
        .{ .scope = .hours_24, .tokens = 14 },
        .{ .scope = .days_7, .tokens = 42 },
        .{ .scope = .days_30, .tokens = 84 },
    }) |case| {
        var report = try buildRollingSnapshot(alloc, case.scope, now, 0, &facts, &.{});
        defer report.deinit(alloc);
        try std.testing.expectEqual(case.scope, report.scope);
        try std.testing.expectEqual(now, report.snapshot_time_ms);
        try std.testing.expectEqual(case.tokens, report.totals.?.total_tokens);
    }
}

test "rolling usage snapshot allocation failure releases every partial result" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            const now = std.time.ms_per_day * 40;
            const facts = [_]GenerationFact{testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/model"), now - 1, 10, 4, 0.25)};
            var report = try buildRollingSnapshot(alloc, .days_30, now, 0, &facts, &.{});
            defer report.deinit(alloc);
            var copied = try report.dupe(alloc);
            defer copied.deinit(alloc);
            try std.testing.expectEqual(@as(u64, 14), copied.totals.?.total_tokens);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "rolling snapshots retain comic attribution without double counting facts" {
    const alloc = std.testing.allocator;
    const now = std.time.ms_per_day * 40;
    var comic = testFact(@constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"), @constCast("provider/comic"), now - 1, 8, 2, 0.125);
    comic.feature_origin = .comic;
    var snapshot = try buildRollingSnapshot(alloc, .days_30, now, 0, &.{ comic, comic }, &.{});
    defer snapshot.deinit(alloc);
    const origin = snapshot.origins.get(.comic);
    try std.testing.expectEqual(@as(u64, 1), origin.invocation_count);
    try std.testing.expectEqual(@as(u64, 10), (try origin.totals()).total_tokens);
    try std.testing.expectEqual(@as(f64, 0.125), (try origin.totals()).total_cost);
    try std.testing.expect(origin.costComplete());
    try std.testing.expectEqual(@as(?u64, 1), snapshot.totals.?.request_count);
    try std.testing.expectEqual(@as(u64, 10), snapshot.totals.?.total_tokens);
    try std.testing.expect(!snapshot.origins.get(.dream).hasUsage());
    try std.testing.expect(!snapshot.origins.get(.general).hasUsage());
}
