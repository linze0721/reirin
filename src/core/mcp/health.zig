const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const mcp_contract = @import("mcp_contract.zig");
const text_utils = @import("../shared/text_utils.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/mcp.zig");
const project_config = @import("project_config.zig");
const localized_text = @import("../i18n/localized_text.zig");
const LocalizedText = localized_text.LocalizedText;

const Allocator = std.mem.Allocator;
const max_pending_summary_names: usize = 4;

pub const ConnectionState = enum {
    disconnected,
    disabled,
    connecting,
    ready,
    failed,
};

pub fn observedConnection(
    published: ConnectionState,
    transport_running: ?bool,
) ConnectionState {
    if (published == .ready and transport_running == false) return .failed;
    return published;
}

pub fn retryDelay(retry_at_ms: ?u64, captured_at_ms: u64) ?u64 {
    const retry_at = retry_at_ms orelse return null;
    return retry_at -| captured_at_ms;
}

pub const AuthenticationState = enum {
    none,
    configured,
    authenticated,
    required,
};

/// The single product-level status of a configured server. Surfaces that
/// render connection/authentication state (list, summary, menu, trace, model
/// catalog, find_tool) derive from this classification instead of
/// re-classifying the raw axes; menus may additionally model their own axes
/// (reloading, trust admission) on top.
pub const Status = enum {
    disabled,
    connecting,
    ready,
    needs_auth,
    failed,
    unavailable,
    on_demand,
};

/// Classifies one server from its connection and authentication axes.
/// Precedence is deliberate: a disabled server needs enabling, not auth;
/// a server with a pending auth challenge needs auth regardless of how the
/// connection attempt ended; only then does the connection axis apply.
pub fn classify(
    connection: ConnectionState,
    authentication: AuthenticationState,
    deferred: bool,
) Status {
    if (connection == .disabled) return .disabled;
    if (authentication == .required) return .needs_auth;
    return switch (connection) {
        .disabled => unreachable,
        .connecting => .connecting,
        .ready => .ready,
        .failed => .failed,
        .disconnected => if (deferred) .on_demand else .unavailable,
    };
}

pub const CacheFreshness = enum {
    unavailable,
    fresh,
    stale,
    refreshing,
    failed_refresh,
};

pub const SubscriptionState = enum {
    unavailable,
    starting,
    active,
    unsupported,
    stopped,
};

pub const CapabilityCounts = struct {
    tools: ?usize = null,
    resources: ?usize = null,
    resource_templates: ?usize = null,
    prompts: ?usize = null,
};

pub fn capabilityCount(advertised: bool, loaded: bool, count: usize) ?usize {
    if (!advertised) return 0;
    return if (loaded) count else null;
}

const SubscriptionObservation = struct {
    present: bool,
    unsupported: bool = false,
    finished: bool = false,
    requires_acknowledgement: bool = false,
    acknowledged: bool = false,
};

pub fn subscriptionStateFor(observation: SubscriptionObservation) SubscriptionState {
    if (!observation.present) return .unavailable;
    if (observation.unsupported) return .unsupported;
    if (observation.finished) return .stopped;
    if (!observation.requires_acknowledgement or observation.acknowledged) return .active;
    return .starting;
}
/// Identifies host-authored fallback prose without interpreting server text.
pub const FailureKind = enum { required_disabled, authentication, connection };

pub const ServerSnapshot = struct {
    configured_name: []u8,
    identity_name: ?[]u8 = null,
    negotiated_name: ?[]u8,
    negotiated_version: ?[]u8,
    source: mcp_contract.ConfigSource,
    scope: mcp_contract.ConfigScope,
    workspace_admission: ?mcp_contract.WorkspaceAdmission = null,
    required: bool,
    transport: mcp_contract.McpTransport,
    protocol_version: ?[]u8,
    connection: ConnectionState,
    reloading: bool = false,
    authentication: AuthenticationState,
    counts: CapabilityCounts,
    cache_freshness: CacheFreshness,
    subscription: SubscriptionState,
    runtime_generation: u64,
    catalog_generation: u64,
    retry_attempt: u8,
    retry_in_ms: ?u64,
    last_successful_discovery_ms: ?u64,
    failure: ?[]u8,
    failure_kind: ?FailureKind = null,

    pub fn deinit(self: *ServerSnapshot, alloc: Allocator) void {
        mem_utils.free(alloc, self.configured_name);
        if (self.identity_name) |name| mem_utils.free(alloc, name);
        if (self.negotiated_name) |value| mem_utils.free(alloc, value);
        if (self.negotiated_version) |value| mem_utils.free(alloc, value);
        if (self.protocol_version) |value| mem_utils.free(alloc, value);
        if (self.failure) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }

    /// Borrows the exact configured identity for this snapshot's lifetime.
    pub fn identity(self: *const ServerSnapshot) []const u8 {
        return self.identity_name orelse self.configured_name;
    }
};

pub fn sameState(a: Snapshot, b: Snapshot) bool {
    if (a.servers.len != b.servers.len or a.configuration_issues.len != b.configuration_issues.len) return false;
    for (a.configuration_issues, b.configuration_issues) |left, right| {
        if (!std.mem.eql(u8, left.message, right.message)) return false;
    }
    for (a.servers, b.servers) |left, right| {
        if (left.failure_kind != right.failure_kind) return false;
        const left_text = [_]?[]const u8{ left.identity(), left.configured_name, left.negotiated_name, left.negotiated_version, left.protocol_version, left.failure };
        const right_text = [_]?[]const u8{ right.identity(), right.configured_name, right.negotiated_name, right.negotiated_version, right.protocol_version, right.failure };
        for (left_text, right_text) |x, y| {
            if (x) |value| {
                if (y == null or !std.mem.eql(u8, value, y.?)) return false;
            } else if (y != null) return false;
        }
        if (!std.meta.eql(
            .{ left.source, left.scope, left.workspace_admission, left.required, left.transport, left.connection, left.reloading, left.authentication, left.counts, left.cache_freshness, left.subscription, left.runtime_generation, left.catalog_generation, left.retry_attempt, left.retry_in_ms, left.last_successful_discovery_ms },
            .{ right.source, right.scope, right.workspace_admission, right.required, right.transport, right.connection, right.reloading, right.authentication, right.counts, right.cache_freshness, right.subscription, right.runtime_generation, right.catalog_generation, right.retry_attempt, right.retry_in_ms, right.last_successful_discovery_ms },
        )) return false;
    }
    return true;
}

pub const ConfigurationIssue = struct {
    message: []u8,
    /// Owned typed source for display only; `message` remains canonical English.
    workspace_diagnostic: ?project_config.WorkspaceDiagnostic = null,

    pub fn init(alloc: Allocator, diagnostic: project_config.WorkspaceDiagnostic) Allocator.Error!ConfigurationIssue {
        const message = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        errdefer alloc.free(message);
        return .{ .message = message, .workspace_diagnostic = try diagnostic.clone(alloc) };
    }

    /// Returns owned human display text without changing canonical JSON/model text.
    pub fn displayMessage(self: ConfigurationIssue, alloc: Allocator, locale: i18n.Locale) Allocator.Error![]u8 {
        if (locale != .en) {
            if (self.workspace_diagnostic) |diagnostic| return project_config.renderWorkspaceDiagnosticLocalized(alloc, locale, diagnostic);
        }
        return alloc.dupe(u8, self.message);
    }

    /// Returns owned semantic presentation without flattening typed diagnostics.
    pub fn displayText(self: ConfigurationIssue, alloc: Allocator) Allocator.Error!LocalizedText {
        const diagnostic = self.workspace_diagnostic orelse return (LocalizedText{ .literal = self.message }).clone(alloc);
        const server = if (diagnostic.server_name) |name| try text_utils.encodeTerminalSafe(alloc, name, 160) else null;
        defer if (server) |value| alloc.free(value.bytes);
        const server_text: LocalizedText = if (server) |value| .{ .literal = value.bytes } else localized_text.text(.mcp, "unknown");
        if (diagnostic.cause == .missing_environment_variable) {
            const variable = if (diagnostic.environment_variable) |name| try text_utils.encodeTerminalSafe(alloc, name, 128) else null;
            defer if (variable) |value| alloc.free(value.bytes);
            const variable_text: LocalizedText = if (variable) |value| .{ .literal = value.bytes } else localized_text.text(.mcp, "unknown");
            const field = if (diagnostic.environment_field) |value| enumText(value) else localized_text.text(.mcp, "value");
            return localized_text.format(.mcp, "project_missing_environment", &.{
                .{ .text = server_text }, .{ .text = field }, .{ .text = variable_text }, .{ .text = variable_text },
            }).clone(alloc);
        }
        return localized_text.format(.mcp, "project_skipped", &.{ .{ .text = server_text }, .{ .text = enumText(diagnostic.cause) } }).clone(alloc);
    }

    pub fn deinit(self: *ConfigurationIssue, alloc: Allocator) void {
        mem_utils.free(alloc, self.message);
        if (self.workspace_diagnostic) |*diagnostic| diagnostic.deinit(alloc);
        self.* = undefined;
    }
};

pub const ConfiguredServerSnapshot = struct {
    configured_name: []u8,
    source: mcp_contract.ConfigSource,
    scope: mcp_contract.ConfigScope,
    workspace_admission: ?mcp_contract.WorkspaceAdmission = null,
    required: bool,
    transport: mcp_contract.McpTransport,

    pub fn deinit(self: *ConfiguredServerSnapshot, alloc: Allocator) void {
        mem_utils.free(alloc, self.configured_name);
        self.* = undefined;
    }
};

const LocalConfigSnapshot = struct {
    servers: []ConfiguredServerSnapshot,
    configuration_issues: []ConfigurationIssue,

    pub fn deinit(self: *LocalConfigSnapshot, alloc: Allocator) void {
        for (self.servers) |*server| server.deinit(alloc);
        mem_utils.free(alloc, self.servers);
        for (self.configuration_issues) |*issue| issue.deinit(alloc);
        mem_utils.free(alloc, self.configuration_issues);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    captured_at_ms: u64,
    servers: []ServerSnapshot,
    configuration_issues: []ConfigurationIssue = &.{},

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        for (self.servers) |*server| server.deinit(alloc);
        mem_utils.free(alloc, self.servers);
        for (self.configuration_issues) |*issue| issue.deinit(alloc);
        mem_utils.free(alloc, self.configuration_issues);
        self.* = undefined;
    }
};

pub const LocalConfigInspection = struct {
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic = .clear,
    snapshot: LocalConfigSnapshot,
    inspection_error: ?[]const u8 = null,

    pub fn deinit(self: *LocalConfigInspection, alloc: Allocator) void {
        self.snapshot.deinit(alloc);
        self.* = undefined;
    }
};

pub const InspectLocalConfigFn = *const fn (
    Allocator,
    []const u8,
) error{OutOfMemory}!LocalConfigInspection;

pub fn inspectLocalConfigUnavailable(
    alloc: Allocator,
    _: []const u8,
) error{OutOfMemory}!LocalConfigInspection {
    const servers = try alloc.alloc(ConfiguredServerSnapshot, 0);
    errdefer mem_utils.free(alloc, servers);
    return .{ .snapshot = .{
        .servers = servers,
        .configuration_issues = try alloc.alloc(ConfigurationIssue, 0),
    } };
}

pub const StartupDecision = enum {
    ready,
    degraded,
    blocked,
};

pub fn startupDecision(servers: []const ServerSnapshot) StartupDecision {
    var degraded = false;
    for (servers) |server| {
        const status = classify(server.connection, server.authentication, false);
        if (status == .ready or status == .disabled and !server.required) continue;
        if (server.required) return .blocked;
        degraded = true;
    }
    return if (degraded) .degraded else .ready;
}

pub fn publishCandidateForDecision(decision: StartupDecision) bool {
    return decision != .blocked;
}

/// Returns independently owned semantic health presentation. Every host label
/// stays a catalog reference until a consuming terminal or connection renders it.
pub fn healthText(alloc: Allocator, snapshot: Snapshot) Allocator.Error!LocalizedText {
    if (snapshot.servers.len == 0 and snapshot.configuration_issues.len == 0) return localized_text.text(.mcp, "empty").clone(alloc);
    var parts: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &parts);
    if (snapshot.servers.len > 0) {
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "health_title", &.{
            .{ .unsigned = snapshot.servers.len }, .{ .text = localized_text.text(.mcp, if (snapshot.servers.len == 1) "server" else "servers") },
        }));
    }
    for (snapshot.servers) |server| {
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "health_server", &.{
            .{ .string = server.configured_name },                                                   .{ .text = enumText(server.source) },                                             .{ .text = enumText(server.scope) },
            .{ .text = localized_text.text(.mcp, if (server.required) "required" else "optional") }, .{ .string = @tagName(server.transport) },                                        .{ .text = enumText(server.connection) },
            .{ .text = enumText(server.authentication) },                                            .{ .text = enumText(classify(server.connection, server.authentication, false)) },
        }));
        if (server.workspace_admission) |admission| try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "admission", &.{.{ .text = enumText(admission) }}));
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "negotiated", &.{
            .{ .text = if (server.negotiated_name) |value| .{ .literal = value } else localized_text.text(.mcp, "unavailable") },
            .{ .text = if (server.negotiated_version) |value| .{ .literal = value } else localized_text.text(.mcp, "unavailable") },
            .{ .text = if (server.protocol_version) |value| .{ .literal = value } else localized_text.text(.mcp, "unavailable") },
        }));
        inline for (.{ "tools", "resources", "templates", "prompts" }, .{ server.counts.tools, server.counts.resources, server.counts.resource_templates, server.counts.prompts }) |id, count| {
            try appendBorrowed(alloc, &parts, localized_text.text(.mcp, id));
            if (count) |value| {
                try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "count", &.{.{ .unsigned = value }}));
            } else {
                try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "unknown"));
            }
        }
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "cache_subscription", &.{ .{ .text = enumText(server.cache_freshness) }, .{ .text = enumText(server.subscription) } }));
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "retry", &.{.{ .unsigned = server.retry_attempt }}));
        if (server.retry_in_ms) |value| {
            try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "count", &.{.{ .unsigned = value }}));
        } else {
            try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "none"));
        }
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "discovery", &.{.{ .text = localized_text.text(.mcp, if (server.last_successful_discovery_ms == null) "pending" else "completed") }}));
        try appendBorrowed(alloc, &parts, .{ .literal = "\n" });
        if (server.failure != null) {
            try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "failure_prefix"));
            try appendOwned(alloc, &parts, try failureText(alloc, server.configured_name, server.failure_kind, server.failure));
            try appendBorrowed(alloc, &parts, .{ .literal = "\n" });
        }
    }
    if (snapshot.configuration_issues.len > 0) {
        try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "configuration_errors"));
        for (snapshot.configuration_issues) |issue| {
            try appendBorrowed(alloc, &parts, .{ .literal = "  " });
            try appendOwned(alloc, &parts, try issue.displayText(alloc));
            try appendBorrowed(alloc, &parts, .{ .literal = "\n" });
        }
    }
    return .{ .concat = try parts.toOwnedSlice(alloc) };
}

fn enumText(value: anytype) LocalizedText {
    return localized_text.text(.mcp, @tagName(value));
}

fn appendOwned(alloc: Allocator, parts: *std.ArrayList(LocalizedText), value: LocalizedText) Allocator.Error!void {
    errdefer value.deinit(alloc);
    try parts.append(alloc, value);
}

fn appendBorrowed(alloc: Allocator, parts: *std.ArrayList(LocalizedText), value: LocalizedText) Allocator.Error!void {
    try appendOwned(alloc, parts, try value.clone(alloc));
}

fn freeParts(alloc: Allocator, parts: *std.ArrayList(LocalizedText)) void {
    for (parts.items) |part| part.deinit(alloc);
    parts.deinit(alloc);
}

/// Returns independently owned semantic display text. Host fallback prose retains
/// its catalog identity; `failure` must be the already-sanitized external bytes
/// from a health snapshot. Canonical snapshot/model failure strings are untouched.
pub fn failureText(
    alloc: Allocator,
    configured_name: []const u8,
    failure_kind: ?FailureKind,
    failure: ?[]const u8,
) Allocator.Error!LocalizedText {
    if (failure_kind) |kind| return switch (kind) {
        .required_disabled => localized_text.text(.mcp, "enable_required").clone(alloc),
        .authentication => localized_text.format(.mcp, "authentication_required", &.{.{ .string = configured_name }}).clone(alloc),
        .connection => localized_text.text(.mcp, "connection_failed").clone(alloc),
    };
    if (failure) |value| return (LocalizedText{ .literal = value }).clone(alloc);
    return localized_text.text(.mcp, "check_configuration").clone(alloc);
}

/// Returns independently owned semantic summary with typed counts and labels.
pub fn summaryText(alloc: Allocator, snapshot: Snapshot) Allocator.Error!LocalizedText {
    if (snapshot.servers.len == 0 and snapshot.configuration_issues.len == 0) return localized_text.text(.mcp, "summary_empty").clone(alloc);
    if (snapshot.servers.len == 0) return localized_text.format(.mcp, "summary_errors", &.{
        .{ .unsigned = snapshot.configuration_issues.len },
        .{ .text = localized_text.text(.mcp, if (snapshot.configuration_issues.len == 1) "error_singular" else "error_plural") },
    }).clone(alloc);
    var ready: usize = 0;
    var connecting: usize = 0;
    var auth_required: usize = 0;
    var failed: usize = 0;
    var first_auth_server: ?[]const u8 = null;
    var pending_names: [max_pending_summary_names][]const u8 = undefined;
    var pending_count: usize = 0;
    for (snapshot.servers) |server| {
        if (server.source == .workspace and
            server.workspace_admission == .pending)
        {
            if (pending_count < pending_names.len) {
                pending_names[pending_count] = server.configured_name;
            }
            pending_count += 1;
        }
        switch (classify(server.connection, server.authentication, false)) {
            .needs_auth => {
                auth_required += 1;
                if (first_auth_server == null) first_auth_server = server.configured_name;
            },
            .ready => ready += 1,
            .connecting => connecting += 1,
            .failed => failed += 1,
            .disabled, .unavailable, .on_demand => {},
        }
    }

    var parts: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &parts);
    try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "summary", &.{
        .{ .unsigned = snapshot.servers.len }, .{ .text = localized_text.text(.mcp, if (snapshot.servers.len == 1) "server" else "servers") },
        .{ .unsigned = ready },                .{ .unsigned = connecting },
        .{ .unsigned = auth_required },        .{ .unsigned = failed },
    }));
    if (first_auth_server) |name| try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "run_auth", &.{.{ .string = name }}));
    if (pending_count > 0) {
        try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "pending_approval"));
        const rendered_count = @min(pending_count, pending_names.len);
        for (pending_names[0..rendered_count], 0..) |name, index| {
            if (index > 0) try appendBorrowed(alloc, &parts, .{ .literal = ", " });
            const encoded = try text_utils.encodeTerminalSafe(alloc, name, 128);
            try appendOwned(alloc, &parts, .{ .literal = encoded.bytes });
        }
        if (pending_count > rendered_count) try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "more", &.{.{ .unsigned = pending_count - rendered_count }}));
        try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "sentence_end"));
    }
    if (snapshot.configuration_issues.len > 0) try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "summary_project_errors", &.{.{ .unsigned = snapshot.configuration_issues.len }}));
    try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "list_details"));
    return .{ .concat = try parts.toOwnedSlice(alloc) };
}

/// One-shot semantic startup notice derived from the shared classification.
/// Returns independently owned text, or null when no attention is needed.
pub fn startupNoticeText(alloc: Allocator, snapshot: Snapshot) Allocator.Error!?LocalizedText {
    var needs_auth: usize = 0;
    var failed: usize = 0;
    var first_auth: ?[]const u8 = null;
    for (snapshot.servers) |server| {
        switch (classify(server.connection, server.authentication, false)) {
            .needs_auth => {
                needs_auth += 1;
                if (first_auth == null) first_auth = server.configured_name;
            },
            .failed => failed += 1,
            .disabled, .connecting, .ready, .unavailable, .on_demand => {},
        }
    }
    if (needs_auth == 0 and failed == 0) return null;

    var parts: std.ArrayList(LocalizedText) = .empty;
    errdefer freeParts(alloc, &parts);
    try appendBorrowed(alloc, &parts, localized_text.format(.mcp, if (needs_auth + failed == 1) "startup_one" else "startup_many", &.{.{ .unsigned = needs_auth + failed }}));
    if (needs_auth > 0) try appendBorrowed(alloc, &parts, localized_text.format(.mcp, if (needs_auth == 1) "startup_auth_one" else "startup_auth_many", &.{.{ .unsigned = needs_auth }}));
    if (failed > 0) try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "startup_failed", &.{.{ .unsigned = failed }}));
    try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "sentence_end"));
    if (first_auth) |name| {
        var encoded = try text_utils.encodeTerminalSafe(alloc, name, 128);
        defer encoded.deinit(alloc);
        try appendBorrowed(alloc, &parts, localized_text.format(.mcp, "run_auth", &.{.{ .string = encoded.bytes }}));
    }
    try appendBorrowed(alloc, &parts, localized_text.text(.mcp, "list_details"));
    return .{ .concat = try parts.toOwnedSlice(alloc) };
}

fn emptyServerSnapshot() ServerSnapshot {
    return .{
        .configured_name = &.{},
        .negotiated_name = null,
        .negotiated_version = null,
        .source = .profile,
        .scope = .profile,
        .required = false,
        .transport = .stdio,
        .protocol_version = null,
        .connection = .disconnected,
        .authentication = .none,
        .counts = .{},
        .cache_freshness = .unavailable,
        .subscription = .unavailable,
        .runtime_generation = 0,
        .catalog_generation = 0,
        .retry_attempt = 0,
        .retry_in_ms = null,
        .last_successful_discovery_ms = null,
        .failure = null,
    };
}

test "classify applies one precedence rule for every surface" {
    const Case = struct {
        connection: ConnectionState,
        authentication: AuthenticationState = .none,
        deferred: bool = false,
        expected: Status,
    };
    const cases = [_]Case{
        .{ .connection = .ready, .expected = .ready },
        .{ .connection = .connecting, .expected = .connecting },
        .{ .connection = .failed, .expected = .failed },
        .{ .connection = .disconnected, .expected = .unavailable },
        .{ .connection = .disconnected, .deferred = true, .expected = .on_demand },
        .{ .connection = .failed, .authentication = .required, .expected = .needs_auth },
        .{ .connection = .disconnected, .authentication = .required, .expected = .needs_auth },
        .{ .connection = .connecting, .authentication = .required, .expected = .needs_auth },
        .{ .connection = .disabled, .expected = .disabled },
        .{ .connection = .disabled, .authentication = .required, .expected = .disabled },
        .{ .connection = .failed, .authentication = .authenticated, .expected = .failed },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            classify(case.connection, case.authentication, case.deferred),
        );
    }
}

test "startupDecision keeps blocking required servers that need authentication" {
    var required_auth = emptyServerSnapshot();
    required_auth.required = true;
    required_auth.connection = .failed;
    required_auth.authentication = .required;
    var servers = [_]ServerSnapshot{required_auth};
    try std.testing.expectEqual(StartupDecision.blocked, startupDecision(&servers));

    var optional_auth = emptyServerSnapshot();
    optional_auth.connection = .failed;
    optional_auth.authentication = .required;
    var optional_servers = [_]ServerSnapshot{optional_auth};
    try std.testing.expectEqual(StartupDecision.degraded, startupDecision(&optional_servers));

    var ready_server = emptyServerSnapshot();
    ready_server.required = true;
    ready_server.connection = .ready;
    ready_server.authentication = .authenticated;
    var ready_servers = [_]ServerSnapshot{ ready_server, optional_auth };
    try std.testing.expectEqual(StartupDecision.degraded, startupDecision(&ready_servers));

    // A ready server with a freshly observed auth challenge classifies as
    // needs_auth, so a required one still blocks and an optional one degrades.
    var ready_challenged = emptyServerSnapshot();
    ready_challenged.required = true;
    ready_challenged.connection = .ready;
    ready_challenged.authentication = .required;
    try std.testing.expectEqual(Status.needs_auth, classify(ready_challenged.connection, ready_challenged.authentication, false));
    var challenged_servers = [_]ServerSnapshot{ready_challenged};
    try std.testing.expectEqual(StartupDecision.blocked, startupDecision(&challenged_servers));
}

test "failure text keeps host fallback catalogs and typed server identity" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { kind: FailureKind, id: []const u8 }{
        .{ .kind = .required_disabled, .id = "enable_required" },
        .{ .kind = .authentication, .id = "authentication_required" },
        .{ .kind = .connection, .id = "connection_failed" },
    };
    for (cases) |case| {
        const failure = try failureText(alloc, "server-raw-name", case.kind, "canonical English remains unchanged");
        defer failure.deinit(alloc);
        try std.testing.expectEqual(localized_text.Catalog.mcp, failure.catalog.catalog);
        try std.testing.expectEqualStrings(case.id, failure.catalog.id);
        if (case.kind == .authentication) {
            try std.testing.expectEqualStrings("server-raw-name", failure.catalog.args[0].string);
        } else {
            try std.testing.expectEqual(@as(usize, 0), failure.catalog.args.len);
        }
        inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
            const rendered = try failure.render(alloc, locale);
            defer alloc.free(rendered);
            const expected = switch (case.kind) {
                .required_disabled => try alloc.dupe(u8, messages.text(locale, .enable_required)),
                .authentication => try messages.allocFormat(alloc, locale, .authentication_required, .{"server-raw-name"}),
                .connection => try alloc.dupe(u8, messages.text(locale, .connection_failed)),
            };
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, rendered);
        }
    }
}

test "failure text preserves raw external bytes and semantic configuration fallback" {
    const alloc = std.testing.allocator;
    const raw = messages.text(.en, .connection_failed);
    const failure = try failureText(alloc, "server", null, raw);
    defer failure.deinit(alloc);
    try std.testing.expectEqualStrings(raw, failure.literal);
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
        const rendered = try failure.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(raw, rendered);
    }
    const fallback = try failureText(alloc, "server", null, null);
    defer fallback.deinit(alloc);
    try std.testing.expectEqualStrings("check_configuration", fallback.catalog.id);
}

test "health presentation keeps nested labels counts and provider bytes semantic" {
    const alloc = std.testing.allocator;
    var server = emptyServerSnapshot();
    server.configured_name = @constCast("server-raw-name");
    server.negotiated_name = @constCast("provider-raw-name");
    server.connection = .failed;
    server.authentication = .required;
    server.counts.tools = 3;
    server.retry_in_ms = 42;
    server.failure = @constCast("canonical authentication failure");
    server.failure_kind = .authentication;
    var servers = [_]ServerSnapshot{server};
    const presentation = try healthText(alloc, .{ .captured_at_ms = 0, .servers = &servers });
    defer presentation.deinit(alloc);
    try std.testing.expectEqualStrings("health_title", presentation.concat[0].catalog.id);
    try std.testing.expectEqual(@as(u64, 1), presentation.concat[0].catalog.args[0].unsigned);
    try std.testing.expectEqualStrings("server", presentation.concat[0].catalog.args[1].text.catalog.id);
    try std.testing.expectEqualStrings("needs_auth", presentation.concat[1].catalog.args[7].text.catalog.id);
    var saw_count = false;
    for (presentation.concat) |part| {
        if (part == .catalog and std.mem.eql(u8, part.catalog.id, "count") and part.catalog.args[0].unsigned == 3) saw_count = true;
    }
    try std.testing.expect(saw_count);
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
        const rendered = try presentation.render(alloc, locale);
        defer alloc.free(rendered);
        const expected_failure = try messages.allocFormat(alloc, locale, .authentication_required, .{"server-raw-name"});
        defer alloc.free(expected_failure);
        try std.testing.expect(std.mem.find(u8, rendered, expected_failure) != null);
        try std.testing.expect(std.mem.find(u8, rendered, "provider-raw-name") != null);
        try std.testing.expect(std.mem.find(u8, rendered, "canonical authentication failure") == null);
    }
    try std.testing.expectEqualStrings("canonical authentication failure", server.failure.?);
}

test "health configuration diagnostics retain typed catalog labels" {
    const alloc = std.testing.allocator;
    const cases = [_]project_config.WorkspaceDiagnostic{
        .{ .server_name = @constCast("server-raw"), .cause = .invalid_entry },
        .{ .server_name = @constCast("server-raw"), .environment_variable = @constCast("TOKEN_RAW"), .environment_field = .http_header, .cause = .missing_environment_variable },
        .{ .cause = .missing_environment_variable },
    };
    for (cases) |diagnostic| {
        var issue = try ConfigurationIssue.init(alloc, diagnostic);
        defer issue.deinit(alloc);
        const presentation = try issue.displayText(alloc);
        defer presentation.deinit(alloc);
        const label_index: usize = 1;
        try std.testing.expectEqual(localized_text.Catalog.mcp, presentation.catalog.args[label_index].text.catalog.catalog);
        inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
            const rendered = try presentation.render(alloc, locale);
            defer alloc.free(rendered);
            const expected = try project_config.renderWorkspaceDiagnosticLocalized(alloc, locale, diagnostic);
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, rendered);
        }
        const canonical = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        defer alloc.free(canonical);
        try std.testing.expectEqualStrings(canonical, issue.message);
    }
}

test "health summary and startup notice keep numeric counts until locale rendering" {
    const alloc = std.testing.allocator;
    var server = emptyServerSnapshot();
    server.configured_name = @constCast("auth-raw-name");
    server.connection = .failed;
    server.authentication = .required;
    var failed_server = emptyServerSnapshot();
    failed_server.connection = .failed;
    var servers = [_]ServerSnapshot{ server, failed_server };
    const snapshot = Snapshot{ .captured_at_ms = 0, .servers = &servers };
    const summary = try summaryText(alloc, snapshot);
    defer summary.deinit(alloc);
    const startup = (try startupNoticeText(alloc, snapshot)).?;
    defer startup.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), summary.concat[0].catalog.args[0].unsigned);
    try std.testing.expectEqualStrings("servers", summary.concat[0].catalog.args[1].text.catalog.id);
    try std.testing.expectEqualStrings("startup_many", startup.concat[0].catalog.id);
    try std.testing.expectEqual(@as(u64, 2), startup.concat[0].catalog.args[0].unsigned);
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
        const rendered_summary = try summary.render(alloc, locale);
        defer alloc.free(rendered_summary);
        const rendered_startup = try startup.render(alloc, locale);
        defer alloc.free(rendered_startup);
        const expected_summary = try messages.allocFormat(alloc, locale, .summary, .{ @as(usize, 2), messages.text(locale, .servers), @as(usize, 0), @as(usize, 0), @as(usize, 1), @as(usize, 1) });
        defer alloc.free(expected_summary);
        const expected_startup = try messages.allocFormat(alloc, locale, .startup_many, .{@as(usize, 2)});
        defer alloc.free(expected_startup);
        try std.testing.expect(std.mem.startsWith(u8, rendered_summary, expected_summary));
        try std.testing.expect(std.mem.startsWith(u8, rendered_startup, expected_startup));
        try std.testing.expect(std.mem.find(u8, rendered_summary, "auth-raw-name") != null);
        try std.testing.expect(std.mem.find(u8, rendered_startup, "auth-raw-name") != null);
    }
    var ready = [_]ServerSnapshot{emptyServerSnapshot()};
    ready[0].connection = .ready;
    try std.testing.expect(try startupNoticeText(alloc, .{ .captured_at_ms = 0, .servers = &ready }) == null);
}

test "semantic health presentations release every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkPresentationTextAllocationFailures, .{});
}

fn checkPresentationTextAllocationFailures(alloc: Allocator) !void {
    var server = emptyServerSnapshot();
    server.configured_name = @constCast("auth-raw-name");
    server.source = .workspace;
    server.scope = .workspace;
    server.workspace_admission = .pending;
    server.authentication = .required;
    server.connection = .failed;
    server.counts = .{ .tools = 3, .resources = 2, .resource_templates = 1, .prompts = 0 };
    server.retry_in_ms = 42;
    server.failure = @constCast("canonical English");
    server.failure_kind = .authentication;
    var servers = [_]ServerSnapshot{server};
    var issues = [_]ConfigurationIssue{.{
        .message = @constCast("canonical diagnostic"),
        .workspace_diagnostic = .{ .cause = .missing_environment_variable, .server_name = @constCast("raw-server"), .environment_variable = @constCast("RAW_TOKEN"), .environment_field = .command },
    }};
    const snapshot = Snapshot{ .captured_at_ms = 0, .servers = &servers, .configuration_issues = &issues };
    const presentation = try healthText(alloc, snapshot);
    defer presentation.deinit(alloc);
    const summary = try summaryText(alloc, snapshot);
    defer summary.deinit(alloc);
    const startup = (try startupNoticeText(alloc, snapshot)).?;
    defer startup.deinit(alloc);
}
