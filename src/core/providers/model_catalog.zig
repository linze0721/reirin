const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const collections = @import("../shared/collections.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const View = enum {
    full,
    picker,
};

pub const FetchInput = struct {
    access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    endpoint: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    view: View = .full,
};

pub const FailureCategory = enum {
    authentication,
    rate_limited,
    gateway_unavailable,
    cancellation,
    transport,
    malformed_response,
    http_status,
    resource_exhausted,
    runtime,
};

pub const Failure = struct {
    category: FailureCategory,
    http_status: ?std.http.Status = null,
    retryable: bool = false,

    pub fn asError(self: Failure) error{
        AuthenticationRejected,
        Cancelled,
        GatewayUnavailable,
        MalformedResponse,
        OutOfMemory,
        RateLimited,
        TransportFailure,
        Unavailable,
    } {
        return switch (self.category) {
            .authentication => error.AuthenticationRejected,
            .rate_limited => error.RateLimited,
            .gateway_unavailable => error.GatewayUnavailable,
            .cancellation => error.Cancelled,
            .transport => error.TransportFailure,
            .malformed_response => error.MalformedResponse,
            .resource_exhausted => error.OutOfMemory,
            .http_status, .runtime => error.Unavailable,
        };
    }

    pub fn allowsPublicFallback(self: Failure) bool {
        if (self.category != .authentication) return false;
        const status = self.http_status orelse return false;
        return status == .unauthorized or status == .forbidden;
    }
};

pub fn failureForHttpStatus(status: std.http.Status) Failure {
    if (status == .unauthorized or status == .forbidden) {
        return .{ .category = .authentication, .http_status = status };
    }
    if (status == .too_many_requests) {
        return .{ .category = .rate_limited, .http_status = status, .retryable = true };
    }

    const code = @intFromEnum(status);
    if (code >= 500 and code < 600) {
        return .{
            .category = .gateway_unavailable,
            .http_status = status,
            .retryable = switch (status) {
                .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout => true,
                else => false,
            },
        };
    }
    return .{ .category = .http_status, .http_status = status };
}

pub const AccessLevel = enum {
    authenticated,
    public_only,
};

pub const AccessMetadata = struct {
    level: AccessLevel,
    source: ?credentials.Source,
    public_only_reason: ?credentials.CatalogPublicOnlyReason,
    private_models_may_be_hidden: bool,

    pub fn init(access: credentials.CatalogAccess) AccessMetadata {
        const public_only_reason = access.publicOnlyReason();
        return .{
            .level = if (public_only_reason == null) .authenticated else .public_only,
            .source = access.credentialSource(),
            .public_only_reason = public_only_reason,
            .private_models_may_be_hidden = public_only_reason != null,
        };
    }
};

pub const Provenance = struct {
    access: AccessMetadata,
    anonymous_fallback_used: bool = false,
    fallback_failure: ?Failure = null,
};

pub const FailedOutcome = struct {
    access: AccessMetadata,
    anonymous_fallback_used: bool,
    failure: Failure,
};

pub const ProviderResult = union(enum) {
    catalog: std.ArrayList(ModelCatalogEntry),
    failure: Failure,
};

pub const CachedLookup = struct {
    /// Owned catalog entries; the caller frees them with `freeModelCatalog`.
    catalog: std.ArrayList(ModelCatalogEntry),
    /// True when the cached entries are fresh and need no background refresh.
    fresh: bool,
};

pub const LookupCachedFn = *const fn (
    ?*anyopaque,
    Allocator,
    FetchInput,
) Allocator.Error!?CachedLookup;

pub const FetchFn = *const fn (
    ?*anyopaque,
    Allocator,
    FetchInput,
) Allocator.Error!ProviderResult;

pub const Provider = struct {
    /// When set, context must outlive every in-flight fetch and capability lookup.
    context: ?*anyopaque = null,
    fetch_fn: FetchFn,
    /// Non-blocking cache lookup without network I/O; null when unavailable.
    lookup_cached_fn: ?LookupCachedFn = null,
    /// Reads already-owned metadata without allocation, I/O, or waiting.
    lookup_capabilities_fn: ?*const fn (?*anyopaque, []const u8) model_capabilities.Capabilities = null,
    provider_id: model_provider.ProviderId = .unselected,
    refresh_interval_ms: ?i64 = null,

    /// Returns owned catalog entries; the caller frees them with `freeModelCatalog`.
    pub fn fetch(self: Provider, alloc: Allocator, input: FetchInput) Allocator.Error!ProviderResult {
        return self.fetch_fn(self.context, alloc, input);
    }

    /// Returns cached catalog entries without network I/O when available.
    pub fn lookupCached(self: Provider, alloc: Allocator, input: FetchInput) Allocator.Error!?CachedLookup {
        const lookup_fn = self.lookup_cached_fn orelse return null;
        return lookup_fn(self.context, alloc, input);
    }

    /// Null means lookup is unsupported, not that the model is unknown.
    pub fn lookupCapabilities(self: Provider, model: []const u8) ?model_capabilities.Capabilities {
        const lookup = self.lookup_capabilities_fn orelse return null;
        return lookup(self.context, model);
    }
};

pub const FetchResult = union(enum) {
    loaded: struct {
        /// Owned catalog entries; the caller frees them with `freeModelCatalog`.
        catalog: std.ArrayList(ModelCatalogEntry),
        provenance: Provenance,
    },
    failed: FailedOutcome,
};

fn failedOutcome(access: credentials.CatalogAccess, anonymous_fallback_used: bool, failure: Failure) FetchResult {
    return .{ .failed = .{
        .access = .init(access),
        .anonymous_fallback_used = anonymous_fallback_used,
        .failure = failure,
    } };
}

pub fn fetchWithPublicFallback(
    provider: Provider,
    alloc: Allocator,
    input: FetchInput,
) FetchResult {
    const requested_access = AccessMetadata.init(input.access);
    const result = fetchWithPublicFallbackUntraced(provider, alloc, input);
    traceCatalogLoad(requested_access, &result);
    return result;
}

fn fetchWithPublicFallbackUntraced(
    provider: Provider,
    alloc: Allocator,
    input: FetchInput,
) FetchResult {
    var attempt = input;
    const first = provider.fetch(alloc, attempt) catch
        return failedOutcome(attempt.access, false, .{ .category = .resource_exhausted });
    switch (first) {
        .catalog => |catalog| return .{ .loaded = .{
            .catalog = catalog,
            .provenance = .{ .access = .init(attempt.access) },
        } },
        .failure => |failure| {
            if (!failure.allowsPublicFallback()) {
                return failedOutcome(attempt.access, false, failure);
            }
            attempt.access = attempt.access.publicFallbackAfterRejection() orelse
                return failedOutcome(attempt.access, false, failure);

            const fallback = provider.fetch(alloc, attempt) catch
                return failedOutcome(attempt.access, true, .{ .category = .resource_exhausted });
            return switch (fallback) {
                .catalog => |catalog| .{ .loaded = .{
                    .catalog = catalog,
                    .provenance = .{
                        .access = .init(attempt.access),
                        .anonymous_fallback_used = true,
                        .fallback_failure = failure,
                    },
                } },
                .failure => |fallback_failure| failedOutcome(attempt.access, true, fallback_failure),
            };
        },
    }
}

fn traceCatalogLoad(requested: AccessMetadata, result: *const FetchResult) void {
    switch (result.*) {
        .loaded => |loaded| traceCatalogLoadOutcome(
            requested,
            loaded.provenance.access,
            loaded.provenance.anonymous_fallback_used,
            "loaded",
            loaded.provenance.fallback_failure,
        ),
        .failed => |failed| traceCatalogLoadOutcome(
            requested,
            failed.access,
            failed.anonymous_fallback_used,
            "failed",
            failed.failure,
        ),
    }
}

fn traceCatalogLoadOutcome(
    requested: AccessMetadata,
    effective: AccessMetadata,
    anonymous_fallback_used: bool,
    outcome: []const u8,
    failure: ?Failure,
) void {
    const credential_source = if (requested.source) |source| @tagName(source) else "none";
    const public_only_reason = if (effective.public_only_reason) |reason| @tagName(reason) else "none";
    const failure_category = if (failure) |detail| @tagName(detail.category) else "none";
    const retryable = if (failure) |detail|
        if (detail.retryable) "true" else "false"
    else
        "none";
    const common_format = "requested_access={s} credential_source={s} effective_access={s} public_only_reason={s} anonymous_fallback={s} outcome={s} failure_category={s}";
    const common_args = .{
        @tagName(requested.level),
        credential_source,
        @tagName(effective.level),
        public_only_reason,
        if (anonymous_fallback_used) "true" else "false",
        outcome,
        failure_category,
    };

    const http_status = if (failure) |detail| detail.http_status else null;
    if (http_status) |status| {
        telemetry.event(
            if (failure != null) .warn else .info,
            "catalog",
            "model_catalog_load",
            .{},
            common_format ++ " http_status={d} retryable={s}",
            common_args ++ .{ @intFromEnum(status), retryable },
        );
    } else {
        telemetry.event(
            if (failure != null) .warn else .info,
            "catalog",
            "model_catalog_load",
            .{},
            common_format ++ " http_status=none retryable={s}",
            common_args ++ .{retryable},
        );
    }
}

pub const ModelCatalogEntry = struct {
    id: []u8,
    model_type: []u8,
    released: i64 = 0,
    has_tool_use: bool = false,
    has_reasoning: bool = false,
    reasoning_efforts: std.ArrayList(types.ReasoningEffort) = .empty,
    supports_fast_mode: bool = false,
    /// Whether Fast support is known, including an explicit unsupported value.
    /// Unknown entries keep the conservative `supports_fast_mode = false`.
    fast_mode_known: bool = false,
    has_vision: bool = false,
    has_file_input: bool = false,
    /// False when neither the provider configuration nor its catalog declares image support.
    image_input_known: bool = true,
    has_web_search: bool = false,
    has_explicit_caching: bool = false,
    has_implicit_caching: bool = false,
    context_window: u32 = 0,
    max_tokens: u32 = 0,
    web_search_price: ?[]u8 = null,
};

pub fn freeModelCatalog(alloc: std.mem.Allocator, entries: *std.ArrayList(ModelCatalogEntry)) void {
    for (entries.items) |entry| freeModelCatalogEntry(alloc, entry);
    entries.deinit(alloc);
}

fn freeModelCatalogEntry(alloc: std.mem.Allocator, entry: ModelCatalogEntry) void {
    mem_utils.free(alloc, entry.id);
    mem_utils.free(alloc, entry.model_type);
    var reasoning_efforts = entry.reasoning_efforts;
    reasoning_efforts.deinit(alloc);
    if (entry.web_search_price) |price| mem_utils.free(alloc, price);
}

/// Returns owned model id strings in catalog order; caller frees with `collections.freeStringList`.
pub fn projectModelIds(alloc: std.mem.Allocator, candidates: []const ModelCatalogEntry) !std.ArrayList([]u8) {
    var ids: std.ArrayList([]u8) = .empty;
    errdefer collections.freeStringList(alloc, &ids);
    try ids.ensureTotalCapacity(alloc, candidates.len);
    for (candidates) |candidate| {
        try ids.append(alloc, try mem_utils.dupe(alloc, candidate.id));
    }
    return ids;
}

const FallbackProbe = struct {
    failures: [2]?Failure,
    calls: usize = 0,
    anonymous_retry: bool = false,

    fn fetch(raw: ?*anyopaque, _: Allocator, input: FetchInput) Allocator.Error!ProviderResult {
        const self: *FallbackProbe = @ptrCast(@alignCast(raw.?));
        const index = self.calls;
        self.calls += 1;
        if (index == 1) {
            self.anonymous_retry = input.access.authorizationCredential() == null;
        }
        if (self.failures[index]) |failure| return .{ .failure = failure };
        return .{ .catalog = .empty };
    }

    fn provider(self: *FallbackProbe) Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

test "catalog HTTP failure classification preserves policy evidence" {
    for ([_]struct { status: std.http.Status, category: FailureCategory, retryable: bool }{
        .{ .status = .unauthorized, .category = .authentication, .retryable = false },
        .{ .status = .forbidden, .category = .authentication, .retryable = false },
        .{ .status = .too_many_requests, .category = .rate_limited, .retryable = true },
        .{ .status = .internal_server_error, .category = .gateway_unavailable, .retryable = true },
        .{ .status = .not_implemented, .category = .gateway_unavailable, .retryable = false },
        .{ .status = .bad_request, .category = .http_status, .retryable = false },
    }) |expected| {
        const failure = failureForHttpStatus(expected.status);
        try std.testing.expectEqual(expected.category, failure.category);
        try std.testing.expectEqual(expected.status, failure.http_status.?);
        try std.testing.expectEqual(expected.retryable, failure.retryable);
    }
}

test "catalog authentication fallback is anonymous and bounded" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "catalog-trace.log" });
    defer alloc.free(trace_path);
    telemetry.setLogPath(trace_path);
    defer telemetry.setLogPath("");

    const access = credentials.catalogAccessForCredential(.configured, "test-key");
    const rejection = Failure{ .category = .authentication, .http_status = .unauthorized };
    var accepted = FallbackProbe{ .failures = .{ rejection, null } };
    var loaded = fetchWithPublicFallback(accepted.provider(), std.testing.allocator, .{
        .access = access,
        .endpoint = "/v1/models",
    });
    defer freeModelCatalog(std.testing.allocator, &loaded.loaded.catalog);
    try std.testing.expectEqual(AccessLevel.public_only, loaded.loaded.provenance.access.level);
    try std.testing.expectEqual(credentials.Source.configured, loaded.loaded.provenance.access.source.?);
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, loaded.loaded.provenance.access.public_only_reason.?);
    try std.testing.expect(loaded.loaded.provenance.access.private_models_may_be_hidden);
    try std.testing.expect(loaded.loaded.provenance.anonymous_fallback_used);
    try std.testing.expectEqual(FailureCategory.authentication, loaded.loaded.provenance.fallback_failure.?.category);
    try std.testing.expectEqual(std.http.Status.unauthorized, loaded.loaded.provenance.fallback_failure.?.http_status.?);
    try std.testing.expect(!loaded.loaded.provenance.fallback_failure.?.retryable);
    try std.testing.expectEqual(@as(usize, 2), accepted.calls);
    try std.testing.expect(accepted.anonymous_retry);

    for ([_]Failure{
        .{ .category = .authentication },
        .{ .category = .cancellation },
        .{ .category = .transport, .retryable = true },
    }) |failure| {
        var rejected = FallbackProbe{ .failures = .{ failure, null } };
        const failed = fetchWithPublicFallback(rejected.provider(), std.testing.allocator, .{
            .access = access,
            .endpoint = "/v1/models",
        }).failed;
        try std.testing.expectEqual(failure.category, failed.failure.category);
        try std.testing.expectEqual(AccessLevel.authenticated, failed.access.level);
        try std.testing.expect(!failed.anonymous_fallback_used);
        try std.testing.expectEqual(@as(usize, 1), rejected.calls);
    }

    var twice = FallbackProbe{ .failures = .{ rejection, rejection } };
    const failed = fetchWithPublicFallback(twice.provider(), std.testing.allocator, .{
        .access = access,
        .endpoint = "/v1/models",
    }).failed;
    try std.testing.expectEqual(AccessLevel.public_only, failed.access.level);
    try std.testing.expect(failed.anonymous_fallback_used);
    try std.testing.expectEqual(std.http.Status.unauthorized, failed.failure.http_status.?);
    try std.testing.expectEqual(@as(usize, 2), twice.calls);

    telemetry.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "test-key") == null);
    try std.testing.expect(std.mem.find(u8, trace, "/v1/models") == null);
}

test "strict authenticated catalog requests never retry anonymously" {
    const access = credentials.catalogAccessForCredential(
        .configured,
        "test-token",
    ).withExplicitAuthority();
    const rejection = Failure{ .category = .authentication, .http_status = .unauthorized };
    var probe = FallbackProbe{ .failures = .{ rejection, null } };

    const failed = fetchWithPublicFallback(probe.provider(), std.testing.allocator, .{
        .access = access,
        .endpoint = "/v1/models",
    }).failed;
    try std.testing.expectEqual(AccessLevel.authenticated, failed.access.level);
    try std.testing.expect(!failed.anonymous_fallback_used);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "projectModelIds preserves order and returns owned copies" {
    var first = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    var second = [_]u8{ 'b', 'e', 't', 'a' };
    const candidates = [_]ModelCatalogEntry{
        .{ .id = first[0..], .model_type = @constCast("language") },
        .{ .id = second[0..], .model_type = @constCast("language") },
    };

    var ids = try projectModelIds(std.testing.allocator, &candidates);
    defer collections.freeStringList(std.testing.allocator, &ids);

    first[0] = 'z';
    second[0] = 'y';

    try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    try std.testing.expectEqualStrings("alpha", ids.items[0]);
    try std.testing.expectEqualStrings("beta", ids.items[1]);
}
