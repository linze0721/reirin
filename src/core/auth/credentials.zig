const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const model_provider = @import("../config/model_provider.zig");
const configured_provider = @import("../config/configured_provider.zig");
const provider_keys = @import("provider_keys.zig");
const secret = @import("secret.zig");
const types = @import("../shared/types.zig");
const test_env = @import("../shared/test_env.zig");

pub const Source = types.CredentialSource;

pub const AuthMode = enum {
    local,
    host_managed,
};

const AuthModeError = error{InvalidAuthMode};

pub fn parseAuthMode(value: ?[]const u8) AuthModeError!AuthMode {
    const raw = value orelse return .local;
    if (std.mem.eql(u8, raw, "local")) return .local;
    if (std.mem.eql(u8, raw, "host-managed")) return .host_managed;
    return error.InvalidAuthMode;
}

const CatalogPublicOnly = union(enum) {
    no_credential,
    credential_refresh_failed: Source,
    authenticated_credential_rejected: Source,

    fn credentialSource(self: CatalogPublicOnly) ?Source {
        return switch (self) {
            .no_credential => null,
            .credential_refresh_failed, .authenticated_credential_rejected => |source| source,
        };
    }
};

pub const CatalogPublicOnlyReason = std.meta.Tag(CatalogPublicOnly);

const CatalogAuthority = enum {
    automatic,
    explicit,
};

/// A borrowed authorization decision for one model-catalog request. Public-only
/// states carry no credential bytes; authenticated states carry the only
/// values the request is allowed to send.
pub const CatalogAccess = union(enum) {
    public_only: CatalogPublicOnly,
    authenticated: struct {
        source: Source,
        credential: []const u8,
        account_id: ?[]const u8 = null,
        authority: CatalogAuthority = .automatic,
    },
    host_managed,

    pub fn credentialSource(self: CatalogAccess) ?Source {
        return switch (self) {
            .public_only => |access| access.credentialSource(),
            .authenticated => |access| access.source,
            .host_managed => .host_managed,
        };
    }

    pub fn publicOnlyReason(self: CatalogAccess) ?CatalogPublicOnlyReason {
        const access = self.publicOnly() orelse return null;
        return std.meta.activeTag(access);
    }

    fn publicOnly(self: CatalogAccess) ?CatalogPublicOnly {
        return switch (self) {
            .public_only => |access| access,
            .authenticated, .host_managed => null,
        };
    }

    pub fn publicFallbackAfterRejection(self: CatalogAccess) ?CatalogAccess {
        return switch (self) {
            .public_only, .host_managed => null,
            .authenticated => |access| if (access.authority == .explicit)
                null
            else
                .{ .public_only = .{ .authenticated_credential_rejected = access.source } },
        };
    }

    pub fn withExplicitAuthority(self: CatalogAccess) CatalogAccess {
        return switch (self) {
            .public_only, .host_managed => self,
            .authenticated => |access| blk: {
                var explicit = access;
                explicit.authority = .explicit;
                break :blk .{ .authenticated = explicit };
            },
        };
    }

    pub fn authorizationCredential(self: CatalogAccess) ?[]const u8 {
        return switch (self) {
            .public_only, .host_managed => null,
            .authenticated => |access| access.credential,
        };
    }

    pub fn accountId(self: CatalogAccess) ?[]const u8 {
        const account_id = switch (self) {
            .public_only, .host_managed => return null,
            .authenticated => |access| access.account_id orelse return null,
        };
        return if (account_id.len > 0) account_id else null;
    }
};

pub fn catalogAccessAt(credential: ?Credential, now_ms: i64) CatalogAccess {
    const selected = credential orelse return .{ .public_only = .no_credential };
    if (selected.needsRefreshAt(now_ms)) return catalogAccessAfterRefreshFailure(selected.source);
    return catalogAccessForCredential(selected.source, selected.token);
}

pub fn catalogAccessAfterRefreshFailure(source: Source) CatalogAccess {
    return .{ .public_only = .{ .credential_refresh_failed = source } };
}

pub fn catalogAccessForCredential(source: ?Source, credential: []const u8) CatalogAccess {
    const selected_source = source orelse return .{ .public_only = .no_credential };
    return switch (selected_source) {
        .host_managed => .host_managed,
        .configured => .{ .authenticated = .{ .source = .configured, .credential = credential } },
    };
}

pub const missing_credential_message = "reirin has no model provider configured. Add one to ~/.reirin/settings.json, for example: " ++ minimal_settings_example;
pub const minimal_settings_example = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/llama3\"}";
pub const missing_configured_credential_message = "The configured provider credential is unavailable. Add its API key with /provider or reirin provider add --api-key-stdin.";

test "auth mode accepts only local and host-managed process values" {
    try std.testing.expectEqual(AuthMode.local, try parseAuthMode(null));
    try std.testing.expectEqual(AuthMode.local, try parseAuthMode("local"));
    try std.testing.expectEqual(AuthMode.host_managed, try parseAuthMode("host-managed"));
    try std.testing.expectError(error.InvalidAuthMode, parseAuthMode("host_managed"));
    try std.testing.expectError(error.InvalidAuthMode, parseAuthMode(""));
}

/// One owned credential for a configured provider. `token` is empty for
/// `auth.type == none`.
pub const Credential = struct {
    token: []u8,
    source: Source,
    account_id: ?[]u8 = null,
    refresh_after_ms: ?i64 = null,

    pub fn clone(self: Credential, alloc: std.mem.Allocator) !Credential {
        const token = try mem_utils.dupe(alloc, self.token);
        errdefer secret.zeroAndFree(alloc, token);
        const account_id = if (self.account_id) |value| try mem_utils.dupe(alloc, value) else null;
        return .{
            .token = token,
            .source = self.source,
            .account_id = account_id,
            .refresh_after_ms = self.refresh_after_ms,
        };
    }

    pub fn deinit(self: *Credential, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        if (self.account_id) |account_id| mem_utils.free(alloc, account_id);
        self.* = undefined;
    }

    pub fn accountId(self: Credential) ?[]const u8 {
        return self.account_id;
    }

    pub fn needsRefreshAt(self: Credential, now_ms: i64) bool {
        const refresh_after_ms = self.refresh_after_ms orelse return false;
        return refresh_after_ms <= now_ms;
    }
};

pub const LoadFailure = struct {
    source: Source,
    err: anyerror,
};

pub const Resolution = struct {
    credential: ?Credential = null,
    failure: ?LoadFailure = null,
};

/// Resolves the env-backed credential of one configured provider. The
/// provider must bind against the profile registry; `auth.type == none`
/// yields an empty token, a missing environment variable yields no credential.
pub fn resolveForProvider(alloc: std.mem.Allocator, provider: model_provider.ProviderId) !Resolution {
    var registry = try @import("../config/config_runtime.zig").loadConfiguredProviders(alloc);
    defer registry.deinit(alloc);
    return resolveFromRegistry(alloc, registry, provider);
}

pub fn resolveFromRegistry(alloc: std.mem.Allocator, registry: configured_provider.Registry, provider: model_provider.ProviderId) !Resolution {
    const bound = provider.bind(registry) catch |err| {
        telemetry.log(.warn, "auth", .{}, "configured provider unavailable err={s}", .{@errorName(err)});
        return .{ .failure = .{ .source = .configured, .err = err } };
    };
    const definition = registry.get(bound.label()).?;
    return .{ .credential = try loadDefinitionCredential(alloc, definition.*) };
}

/// Credentialed kinds use only the key stored for the provider ID.
pub fn loadDefinitionCredential(alloc: std.mem.Allocator, definition: configured_provider.Definition) !?Credential {
    if (definition.auth == .none) return .{ .token = try mem_utils.dupe(alloc, ""), .source = .configured };
    const stored = try provider_keys.load(alloc, definition.id) orelse return null;
    return .{ .token = stored, .source = .configured };
}

/// Owned list (slice owned, ids borrowed from `registry`) of configured
/// providers whose credential currently resolves, in registry order.
pub fn connectedProviders(alloc: std.mem.Allocator, registry: configured_provider.Registry) ![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(alloc);
    var needs_keys = false;
    for (registry.definitions) |definition| if (definition.auth != .none) {
        needs_keys = true;
        break;
    };
    var snapshot: provider_keys.Snapshot = if (needs_keys) try provider_keys.Snapshot.loadAll(alloc) else .{};
    defer snapshot.deinit(alloc);
    for (registry.definitions) |definition| {
        if (definition.auth != .none and snapshot.get(definition.id) == null) continue;
        try ids.append(alloc, definition.id);
    }
    return ids.toOwnedSlice(alloc);
}

pub fn sourceLabel(source: Source) []const u8 {
    return switch (source) {
        .host_managed => "host managed",
        .configured => "configured provider",
    };
}

test "configured credentials distinguish keyless missing and unknown providers" {
    const alloc = std.testing.allocator;
    _ = try test_env.stableEmptyTestEnviron();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer test_env.restoreTestEnviron();

    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"none":{"protocol":"openai-chat-completions","base_url":"http://localhost:1/v1","auth":{"type":"none"}},
        \\ "keyed":{"protocol":"anthropic-messages","base_url":"http://localhost:2","auth":{"type":"x-api-key"}}}
    );
    defer registry.deinit(alloc);
    var open = try resolveFromRegistry(alloc, registry, model_provider.parse("none").?);
    defer if (open.credential) |*credential| credential.deinit(alloc);
    try std.testing.expectEqualStrings("", open.credential.?.token);
    try std.testing.expectEqual(Source.configured, open.credential.?.source);
    const keyed = try resolveFromRegistry(alloc, registry, model_provider.parse("keyed").?);
    try std.testing.expect(keyed.credential == null and keyed.failure == null);
    const unknown = try resolveFromRegistry(alloc, registry, model_provider.parse("other").?);
    try std.testing.expect(unknown.credential == null);
    try std.testing.expectEqual(error.UnknownConfiguredProvider, unknown.failure.?.err);
}

test "configured credentials resolve stored keys by provider ID" {
    const alloc = std.testing.allocator;
    _ = try test_env.stableEmptyTestEnviron();
    defer test_env.restoreTestEnviron();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);

    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"slot":{"protocol":"openai-chat-completions","base_url":"http://localhost:1/v1","auth":{"type":"bearer"}},
        \\ "stored":{"protocol":"anthropic-messages","base_url":"http://localhost:2","auth":{"type":"x-api-key"}}}
    );
    defer registry.deinit(alloc);
    const slot = registry.get("slot").?.*;
    const stored = registry.get("stored").?.*;

    // Neither provider has a stored key yet.
    try std.testing.expect(try loadDefinitionCredential(alloc, slot) == null);
    try std.testing.expect(try loadDefinitionCredential(alloc, stored) == null);
    const none_connected = try connectedProviders(alloc, registry);
    defer alloc.free(none_connected);
    try std.testing.expectEqual(@as(usize, 0), none_connected.len);

    try provider_keys.put(alloc, "slot", "stored-slot-key");
    try provider_keys.put(alloc, "stored", "stored-only-key");
    for ([_]struct { definition: configured_provider.Definition, expected: []const u8 }{
        .{ .definition = slot, .expected = "stored-slot-key" },
        .{ .definition = stored, .expected = "stored-only-key" },
    }) |case| {
        var credential = (try loadDefinitionCredential(alloc, case.definition)).?;
        defer credential.deinit(alloc);
        try std.testing.expectEqualStrings(case.expected, credential.token);
    }
    const connected = try connectedProviders(alloc, registry);
    defer alloc.free(connected);
    try std.testing.expectEqual(@as(usize, 2), connected.len);
}

test "configured and host-managed catalog access carry credentials and fall back once" {
    const access = catalogAccessForCredential(.configured, "token");
    try std.testing.expectEqualStrings("token", access.authorizationCredential().?);
    const fallback = access.publicFallbackAfterRejection().?;
    try std.testing.expectEqual(CatalogPublicOnlyReason.authenticated_credential_rejected, fallback.publicOnlyReason().?);
    try std.testing.expect(fallback.authorizationCredential() == null);
    try std.testing.expect(fallback.accountId() == null);
    try std.testing.expect(fallback.publicFallbackAfterRejection() == null);
    try std.testing.expectEqual(Source.configured, fallback.credentialSource().?);
    try std.testing.expect(access.withExplicitAuthority().publicFallbackAfterRejection() == null);
    try std.testing.expectEqual(CatalogPublicOnlyReason.no_credential, catalogAccessAt(null, 0).publicOnlyReason().?);

    const host_managed: CatalogAccess = .host_managed;
    try std.testing.expect(host_managed.authorizationCredential() == null);
    try std.testing.expect(host_managed.accountId() == null);
    try std.testing.expectEqual(Source.host_managed, host_managed.credentialSource().?);
    try std.testing.expect(host_managed.publicOnlyReason() == null);
    try std.testing.expect(host_managed.publicFallbackAfterRejection() == null);
}

test "catalog access withholds credentials at the exact refresh boundary" {
    var token = "private-token".*;
    const credential: Credential = .{ .token = &token, .source = .configured, .refresh_after_ms = 5_000 };
    for ([_]i64{ 4_999, 5_000, 5_001 }) |now_ms| {
        const access = catalogAccessAt(credential, now_ms);
        try std.testing.expectEqual(Source.configured, access.credentialSource().?);
        if (now_ms < 5_000) {
            try std.testing.expectEqualStrings("private-token", access.authorizationCredential().?);
            try std.testing.expect(access.publicOnlyReason() == null);
        } else {
            try std.testing.expect(access.authorizationCredential() == null);
            try std.testing.expect(access.accountId() == null);
            try std.testing.expectEqual(CatalogPublicOnlyReason.credential_refresh_failed, access.publicOnlyReason().?);
            try std.testing.expect(access.publicFallbackAfterRejection() == null);
        }
    }
    const permanent: Credential = .{ .token = &token, .source = .configured };
    try std.testing.expectEqualStrings("private-token", catalogAccessAt(permanent, std.math.maxInt(i64)).authorizationCredential().?);
}
