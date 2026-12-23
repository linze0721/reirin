const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const auth_transition = @import("auth_transition.zig");
const credentials = @import("credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const ui_wake = @import("../shared/ui_wake.zig");

const Allocator = std.mem.Allocator;

const CredentialFailureReason = enum {
    temporary_unavailable,
    invalid_credential,
    invalid_storage,
    persistence_uncertain,
    authority_changed,
};

pub const CredentialFailure = struct {
    source: credentials.Source,
    reason: CredentialFailureReason,

    pub fn retryable(self: CredentialFailure) bool {
        return self.reason == .temporary_unavailable;
    }
};

pub fn classifyCredentialFailure(
    source: credentials.Source,
    err: anyerror,
) CredentialFailure {
    return .{
        .source = source,
        .reason = switch (err) {
            error.CredentialRefreshRejected,
            error.CredentialRefreshUnavailable,
            error.UnknownConfiguredProvider,
            => .invalid_credential,
            error.InvalidSettingsShape,
            error.HomeNotSet,
            error.UserNotSet,
            => .invalid_storage,
            error.CredentialAuthorityChanged,
            error.ConfiguredProviderChanged,
            => .authority_changed,
            else => .temporary_unavailable,
        },
    };
}

pub const FailureReason = enum {
    credential_refresh_failed,
    http_unauthorized,
};

pub const FailureSnapshot = struct {
    source: credentials.Source,
    reason: FailureReason,
    http_status: ?std.http.Status = null,

    pub fn fromHttp(status: std.http.Status, source: ?credentials.Source) ?FailureSnapshot {
        if (status != .unauthorized) return null;
        return .{
            .source = source orelse return null,
            .reason = .http_unauthorized,
            .http_status = status,
        };
    }

    /// Returns owned, detail-free text. The caller owns the returned slice.
    pub fn renderText(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.print("{s} {s}", .{
            credentials.sourceLabel(self.source),
            switch (self.reason) {
                .credential_refresh_failed => "credential refresh failed",
                .http_unauthorized => "authentication failed",
            },
        });
        if (self.http_status) |status| {
            try out.writer.print("  HTTP {d}", .{@intFromEnum(status)});
        }
        return try out.toOwnedSlice();
    }

    /// Returns owned JSON containing only the shared auth-failure facts.
    pub fn renderJson(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: FailureSnapshot, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"source\":");
        try std.json.Stringify.value(credentials.sourceLabel(self.source), .{}, writer);
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.value(@tagName(self.reason), .{}, writer);
        if (self.http_status) |status| {
            try writer.print(",\"http_status\":{d}", .{@intFromEnum(status)});
        }
        try writer.writeByte('}');
    }
};

const CredentialPreparationError = Allocator.Error || error{
    CredentialStorageUnavailable,
    CredentialTemporarilyUnavailable,
    CredentialRefreshPersistenceUncertain,
    CredentialAuthorityChanged,
};

/// Resolves the configured provider's credential. The returned value is owned
/// by the caller and must be released with `Credential.deinit`. Null means the
/// credential slot is empty; configuration failures stay errors.
pub fn prepareCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
) CredentialPreparationError!?credentials.Credential {
    var resolution = credentials.resolveForProvider(alloc, provider) catch |err| failure: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.err, "auth", .{}, "credential preparation failed provider={s} err={s}", .{ provider.label(), @errorName(err) });
        break :failure credentials.Resolution{ .failure = .{ .source = .configured, .err = err } };
    };
    return prepareResolvedCredential(alloc, provider, &resolution);
}

fn prepareResolvedCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    resolution: *credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    var credential = resolution.credential orelse {
        if (resolution.failure) |failure| {
            if (preparationError(classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
        return null;
    };
    resolution.credential = null;
    if (!model_provider.authorizesCredential(provider, credential.source)) {
        credential.deinit(alloc);
        return null;
    }
    return credential;
}

pub fn preparationError(failure: CredentialFailure) ?CredentialPreparationError {
    return switch (failure.reason) {
        .invalid_credential => null,
        .invalid_storage => error.CredentialStorageUnavailable,
        .temporary_unavailable => error.CredentialTemporarilyUnavailable,
        .persistence_uncertain => error.CredentialRefreshPersistenceUncertain,
        .authority_changed => error.CredentialAuthorityChanged,
    };
}

pub fn preparationFailureNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.CredentialStorageUnavailable => "Profile settings could not be read. Check ~/.reirin/settings.json, then retry.",
        error.CredentialTemporarilyUnavailable => "The provider credential is temporarily unavailable. Retry shortly.",
        error.CredentialRefreshPersistenceUncertain => "The provider credential could not be saved.",
        error.CredentialAuthorityChanged => "The configured provider changed. Review ~/.reirin/settings.json before retrying.",
        else => null,
    };
}

/// Returns an owned, secret-free explanation shared by activation surfaces.
pub fn preparationFailureText(alloc: Allocator, provider: model_provider.ProviderId, err: anyerror) ![]u8 {
    const failure = classifyCredentialFailure(.configured, err);
    const normalized = preparationError(failure) orelse
        return std.fmt.allocPrint(alloc, "{s}: {s}", .{ provider.label(), credentials.missing_configured_credential_message });
    return std.fmt.allocPrint(alloc, "{s}: {s}", .{ provider.label(), preparationFailureNotice(normalized).? });
}

pub const StatusSnapshot = struct {
    provider: model_provider.ProviderId = .unselected,
    active_source: ?credentials.Source = null,
    failure: ?CredentialFailure = null,
    provider_configured: bool = false,

    pub fn deinit(self: *StatusSnapshot, alloc: Allocator) void {
        _ = alloc;
        self.* = .{};
    }

    pub fn activeSourceLabel(self: StatusSnapshot) []const u8 {
        return credentials.sourceLabel(self.active_source orelse return "missing");
    }

    pub fn missingHelp(self: StatusSnapshot) ?[]const u8 {
        if (self.active_source != null) return null;
        if (self.failure) |failure| {
            if (preparationError(failure)) |err| return preparationFailureNotice(err);
        }
        if (!self.provider_configured) return credentials.missing_credential_message;
        return credentials.missing_configured_credential_message;
    }

    /// Returns owned doctor status text containing no credential bytes.
    pub fn formatDoctorDetail(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        if (self.missingHelp()) |help| return mem_utils.dupe(alloc, help);
        return std.fmt.allocPrint(alloc, "{s} is configured for {s}", .{ self.activeSourceLabel(), self.provider.label() });
    }
};

/// Diagnostic status for one provider; never exposes credential bytes.
pub fn loadStatusSnapshotForProvider(
    alloc: Allocator,
    provider: ?model_provider.ProviderId,
) !StatusSnapshot {
    const selected = provider orelse return .{};
    var resolution = credentials.resolveForProvider(alloc, selected) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .provider = selected, .provider_configured = true, .failure = classifyCredentialFailure(.configured, err) },
    };
    if (resolution.credential) |*credential| {
        defer credential.deinit(alloc);
        return .{ .provider = selected, .provider_configured = true, .active_source = credential.source };
    }
    return .{
        .provider = selected,
        .provider_configured = resolution.failure == null,
        .failure = if (resolution.failure) |failure| classifyCredentialFailure(failure.source, failure.err) else null,
    };
}

const ProviderCredentialSelection = union(enum) {
    unchanged,
    selected,
    missing,
    failed: credentials.LoadFailure,
};

pub const ProviderPreparationInput = struct {
    target: model_provider.ProviderId,
    catalog_provider: model_catalog.Provider,
    models_path: []const u8,
    preferred_model: ?[]const u8 = null,
    candidate: ?credentials.Credential = null,
};

/// Owns the preparation inputs and outcome until the event loop consumes it.
/// Provider capabilities must outlive the task. Only the worker writes results;
/// the main thread reads them after the release/acquire completion and join.
pub const ProviderPreparation = struct {
    alloc: Allocator,
    input: ProviderPreparationInput,
    host_managed: bool,
    thread: ?std.Thread = null,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    credential: ?credentials.Credential = null,
    catalog: ?model_catalog.ProviderResult = null,
    failure: ?anyerror = null,

    fn start(alloc: Allocator, runtime: *const Runtime, input: ProviderPreparationInput) !*ProviderPreparation {
        const self = try alloc.create(ProviderPreparation);
        self.* = .{
            .alloc = alloc,
            .input = input,
            .host_managed = runtime.isHostManaged(),
        };
        self.input.preferred_model = null;
        self.input.candidate = null;
        self.input.models_path = "";
        errdefer self.deinit();
        self.input.models_path = try mem_utils.dupe(alloc, input.models_path);
        if (input.preferred_model) |value| self.input.preferred_model = try mem_utils.dupe(alloc, value);
        if (input.candidate) |candidate| self.input.candidate = try candidate.clone(alloc);
        self.thread = try io_mod.spawnThread(.{}, run, .{self});
        return self;
    }

    fn run(self: *ProviderPreparation) void {
        defer ui_wake.notify();
        defer self.done.store(true, .release);
        if (self.cancel_requested.load(.seq_cst)) return;
        if (self.input.candidate) |candidate| {
            self.credential = candidate;
            self.input.candidate = null;
        } else if (!self.host_managed) {
            self.credential = prepareCredential(self.alloc, self.input.target) catch |err| {
                self.failure = err;
                return;
            };
            if (self.credential == null) return;
        }
        if (self.cancel_requested.load(.seq_cst)) return;
        const access: credentials.CatalogAccess = if (self.host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredential(self.credential.?.source, self.credential.?.token);
        self.catalog = self.input.catalog_provider.fetch(self.alloc, .{
            .access = access,
            .endpoint = self.input.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        }) catch |err| {
            self.failure = err;
            return;
        };
    }

    pub fn requestCancel(self: *ProviderPreparation) void {
        if (!self.cancel_requested.swap(true, .seq_cst)) {
            telemetry.log(.info, "auth", .{}, "provider preparation cancelled target={s}", .{self.input.target.label()});
        }
    }

    pub fn deinit(self: *ProviderPreparation) void {
        if (self.thread) |thread| {
            self.requestCancel();
            thread.join();
        }
        if (self.credential) |*credential| credential.deinit(self.alloc);
        if (self.input.candidate) |*credential| credential.deinit(self.alloc);
        if (self.catalog) |*result| switch (result.*) {
            .catalog => |*catalog| model_catalog.freeModelCatalog(self.alloc, catalog),
            .failure => {},
        };
        if (self.input.preferred_model) |value| mem_utils.free(self.alloc, value);
        mem_utils.free(self.alloc, self.input.models_path);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

/// Active credential for the selected configured provider.
pub const ActiveCredential = struct {
    api_key: ?[]const u8,
    source: credentials.Source,
};

pub const Runtime = struct {
    const Self = @This();

    auth_mode: credentials.AuthMode = .local,
    selected_credential: ?credentials.Credential = null,
    /// Provider identity that `selected_credential` belongs to.
    selected_provider: model_provider.ProviderId = .unselected,
    credential_failure: ?struct {
        failure: CredentialFailure,
        notice_claimed: bool,
    } = null,
    provider_preparation: ?*ProviderPreparation = null,

    pub fn initWithMode(auth_mode: credentials.AuthMode) Self {
        return .{ .auth_mode = auth_mode };
    }

    pub fn deinit(self: *Self, alloc: Allocator) void {
        self.stopProviderPreparation();
        if (self.selected_credential) |*credential| credential.deinit(alloc);
        self.* = .{};
    }

    /// Borrows the current credential until this runtime replaces or releases it.
    pub fn activeCredential(self: *const Self) ?ActiveCredential {
        if (self.auth_mode == .host_managed) return .{ .api_key = null, .source = .host_managed };
        const credential = self.selected_credential orelse return null;
        return .{
            .api_key = if (credential.token.len > 0) credential.token else null,
            .source = credential.source,
        };
    }

    pub fn apiKey(self: *const Self) ?[]const u8 {
        const credential = self.activeCredential() orelse return null;
        return credential.api_key;
    }

    pub fn isHostManaged(self: *const Self) bool {
        return self.auth_mode == .host_managed;
    }

    pub fn authMode(self: *const Self) credentials.AuthMode {
        return self.auth_mode;
    }

    pub fn modelCatalogAccess(self: *const Self) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        if (self.credentialFailure()) |failure| {
            return credentials.catalogAccessAfterRefreshFailure(failure.source);
        }
        return credentials.catalogAccessAt(self.selected_credential, io_mod.milliTimestamp());
    }

    /// Records recovery state even when silent. Returns true only when claiming
    /// the first requested notice of this failure episode.
    pub fn recordCredentialFailure(
        self: *Self,
        failure: CredentialFailure,
        options: struct { notify: bool = true },
    ) bool {
        const same_failure = if (self.credential_failure) |current|
            current.failure.source == failure.source and current.failure.reason == failure.reason
        else
            false;
        if (!same_failure) self.credential_failure = .{ .failure = failure, .notice_claimed = false };
        if (!options.notify or self.credential_failure.?.notice_claimed) return false;
        self.credential_failure.?.notice_claimed = true;
        return true;
    }

    pub fn credentialFailure(self: *const Self) ?CredentialFailure {
        const episode = self.credential_failure orelse return null;
        return episode.failure;
    }

    pub fn credentialSource(self: *const Self) ?credentials.Source {
        if (self.auth_mode == .host_managed) return .host_managed;
        const credential = self.selected_credential orelse return null;
        return credential.source;
    }

    pub fn accountId(self: *const Self) ?[]const u8 {
        if (self.auth_mode == .host_managed) return null;
        const credential = self.selected_credential orelse return null;
        return credential.accountId();
    }

    /// True when the runtime holds a credential for exactly `provider`.
    pub fn hasCredentialFor(self: *const Self, provider: model_provider.ProviderId) bool {
        if (self.auth_mode == .host_managed) return true;
        if (self.selected_credential == null) return false;
        return self.selected_provider.eql(provider);
    }

    pub fn statusSnapshot(self: *const Self, provider: model_provider.ProviderId) StatusSnapshot {
        if (self.auth_mode == .host_managed) return .{ .provider = provider, .provider_configured = true, .active_source = .host_managed };
        return .{
            .provider = provider,
            .provider_configured = provider.isSelected(),
            .active_source = if (self.hasCredentialFor(provider)) self.credentialSource() else null,
            .failure = self.credentialFailure(),
        };
    }

    pub fn recordStartupFailure(self: *Self, load_failure: ?credentials.LoadFailure) void {
        if (self.auth_mode == .local and self.selected_credential == null) {
            self.credential_failure = if (load_failure) |failure| .{
                .failure = classifyCredentialFailure(failure.source, failure.err),
                .notice_claimed = true,
            } else null;
        }
    }

    pub fn beginProviderPreparation(self: *Self, alloc: Allocator, input: ProviderPreparationInput) !void {
        if (self.provider_preparation != null) return error.ProviderPreparationInProgress;
        self.provider_preparation = try ProviderPreparation.start(alloc, self, input);
    }

    pub fn providerPreparationPending(self: *const Self) bool {
        return self.provider_preparation != null;
    }

    pub fn cancelProviderPreparation(self: *Self) bool {
        const task = self.provider_preparation orelse return false;
        task.requestCancel();
        return true;
    }

    pub fn takeProviderPreparation(self: *Self) ?*ProviderPreparation {
        const task = self.provider_preparation orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.thread) |thread| thread.join();
        task.thread = null;
        self.provider_preparation = null;
        return task;
    }

    pub fn stopProviderPreparation(self: *Self) void {
        const task = self.provider_preparation orelse return;
        self.provider_preparation = null;
        task.deinit();
    }

    /// Moves `credential` into this runtime for `provider` and returns whether
    /// any observed credential field changed.
    pub fn adoptCredential(
        self: *Self,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        credential: *credentials.Credential,
    ) bool {
        return self.adoptPreparedCredential(alloc, provider, credential) != .none;
    }

    pub fn adoptPreparedCredential(
        self: *Self,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        credential: *credentials.Credential,
    ) auth_transition.CredentialChange {
        const change = self.preparedCredentialChange(provider, credential.*);
        if (change == .authority) _ = self.cancelProviderPreparation();
        if (self.selected_credential) |*selected| selected.deinit(alloc);
        self.selected_credential = credential.*;
        self.selected_provider = provider;
        self.credential_failure = null;
        credential.token = &.{};
        credential.account_id = null;
        return change;
    }

    pub fn preparedCredentialChange(
        self: *const Self,
        provider: model_provider.ProviderId,
        credential: credentials.Credential,
    ) auth_transition.CredentialChange {
        const selected = self.selected_credential orelse return .authority;
        return auth_transition.decideCredentialChange(
            .{ .provider = self.selected_provider, .source = selected.source },
            .{ .provider = provider, .source = credential.source },
            !std.mem.eql(u8, selected.token, credential.token),
        );
    }

    /// Loads the configured credential for `provider` unless it is already held.
    pub fn selectForProvider(
        self: *Self,
        alloc: Allocator,
        provider: model_provider.ProviderId,
    ) Allocator.Error!ProviderCredentialSelection {
        if (self.auth_mode == .host_managed) return .unchanged;
        var resolution = credentials.resolveForProvider(alloc, provider) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = .{ .source = .configured, .err = err } };
        };
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        if (resolution.credential) |*credential| {
            return if (self.adoptCredential(alloc, provider, credential)) .selected else .unchanged;
        }
        if (resolution.failure) |failure| return .{ .failed = failure };
        if (self.selected_credential) |*credential| credential.deinit(alloc);
        self.selected_credential = null;
        return .missing;
    }
};

fn testCredential(alloc: Allocator, token: []const u8) !credentials.Credential {
    return .{ .token = try mem_utils.dupe(alloc, token), .source = .configured };
}

test "host-managed runtime exposes authority without local credential state" {
    var runtime = Runtime.initWithMode(.host_managed);
    defer runtime.deinit(std.testing.allocator);
    try std.testing.expect(runtime.isHostManaged());
    try std.testing.expect(runtime.apiKey() == null);
    try std.testing.expectEqual(credentials.Source.host_managed, runtime.credentialSource().?);
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, runtime.modelCatalogAccess());
    try std.testing.expect(runtime.hasCredentialFor(.unselected));
}

test "auth runtime adoption is scoped to the provider and distinguishes rotation from authority" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var local = model_provider.ProviderId.named("local");
    local.configured.binding = @splat(1);
    var first = try testCredential(alloc, "token-a");
    defer first.deinit(alloc);
    try std.testing.expect(runtime.adoptCredential(alloc, local, &first));
    try std.testing.expectEqualStrings("token-a", runtime.apiKey().?);
    try std.testing.expect(runtime.hasCredentialFor(local));
    try std.testing.expect(!runtime.hasCredentialFor(model_provider.ProviderId.named("remote")));
    const cases = [_]struct {
        label: []const u8,
        binding: u8,
        token: []const u8,
        change: auth_transition.CredentialChange,
    }{
        .{ .label = "local", .binding = 1, .token = "token-a", .change = .none },
        .{ .label = "local", .binding = 1, .token = "token-b", .change = .secret_only },
        .{ .label = "local", .binding = 2, .token = "token-b", .change = .authority },
        .{ .label = "remote", .binding = 3, .token = "token-b", .change = .authority },
    };
    inline for (cases) |case| {
        var provider = model_provider.ProviderId.named(case.label);
        provider.configured.binding = @splat(case.binding);
        if (!runtime.selected_provider.eql(provider)) {
            try std.testing.expect(!runtime.hasCredentialFor(provider));
            var status = runtime.statusSnapshot(provider);
            defer status.deinit(alloc);
            try std.testing.expect(status.active_source == null);
        }
        var candidate = try testCredential(alloc, case.token);
        defer candidate.deinit(alloc);
        try std.testing.expectEqual(case.change, runtime.adoptPreparedCredential(alloc, provider, &candidate));
        try std.testing.expectEqualStrings(case.token, runtime.apiKey().?);
        try std.testing.expect(runtime.hasCredentialFor(provider));
        try std.testing.expectEqual(@as(usize, 0), candidate.token.len);
    }
}

test "auth-none credentials authorize without exposing a key" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var open = try testCredential(alloc, "");
    defer open.deinit(alloc);
    _ = runtime.adoptCredential(alloc, model_provider.ProviderId.named("local"), &open);
    try std.testing.expect(runtime.apiKey() == null);
    try std.testing.expectEqual(credentials.Source.configured, runtime.activeCredential().?.source);
}

test "credential failure episodes deduplicate and clear on adoption" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    const failure = classifyCredentialFailure(.configured, error.ConnectionResetByPeer);
    try std.testing.expect(failure.retryable());
    try std.testing.expect(!runtime.recordCredentialFailure(failure, .{ .notify = false }));
    try std.testing.expect(runtime.recordCredentialFailure(failure, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(failure, .{}));
    var credential = try testCredential(alloc, "token");
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, model_provider.ProviderId.named("local"), &credential);
    try std.testing.expect(runtime.credentialFailure() == null);
}
